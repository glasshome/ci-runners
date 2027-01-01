# Self-hosted GitHub Actions runners for the glasshome org: ephemeral, one
# system user each, rootless Podman behind the `docker` command.
{
  config,
  lib,
  pkgs,
  ...
}:
let
  cfg = config.glasshome.ciRunner;
  podman = config.virtualisation.podman.package;
  # The runner's sandbox implies NoNewPrivileges, which blocks newuidmap; the
  # user's own podman.socket runs outside it.
  docker = pkgs.writeShellScriptBin "docker" ''
    socket="unix:///run/user/$(id -u)/podman/podman.sock"
    export XDG_RUNTIME_DIR="$HOME/.cache/podman-client"
    mkdir -p "$XDG_RUNTIME_DIR"
    exec ${podman}/bin/podman --remote --url "$socket" "$@"
  '';
  # hashFiles() runs externals/node20 until runner 2.338; nixpkgs ships 2.337 with node24 only.
  # A relinked copy (no rebuild) adds node20 -> node24. Remove once nixpkgs has 2.338.
  relinkNode20 =
    pkg:
    pkgs.runCommand "${pkg.name}-node20" { inherit (pkg) version; } ''
      cp -a ${pkg} $out
      chmod -R u+w $out
      grep -rlI ${pkg} $out | xargs sed -i "s|${pkg}|$out|g"
      ln -s ${pkgs.nodejs_24} $out/lib/externals/node20
    '';
  # The runner module applies .override { nodeRuntimes }; keep that working on the copy.
  runnerPackage =
    if lib.versionAtLeast cfg.package.version "2.338" then
      cfg.package
    else
      lib.makeOverridable (args: relinkNode20 (cfg.package.override args)) { };
  indices = lib.range 1 cfg.count;
  units = toString (map (i: "github-runner-${userOf i}") indices);
  # Exit 0 when the named runner is online and idle; looked up by name, since the org list
  # fills with stale hosted-runner registrations.
  idle = pkgs.writeShellScript "ci-runner-idle" ''
    set -o pipefail
    ${pkgs.curl}/bin/curl -fsS -m 10 \
      -H "Authorization: Bearer $(cat ${cfg.tokenFile})" -H "Accept: application/vnd.github+json" \
      "https://api.github.com/orgs/glasshome/actions/runners?name=$1" \
      | ${pkgs.jq}/bin/jq -e 'any(.runners[]; .status == "online" and (.busy | not))' >/dev/null
  '';
  standby = pkgs.writeShellScript "ci-runner-standby" ''
    while :; do
      for name in ${lib.escapeShellArgs cfg.standbyFor}; do
        ${idle} "$name" && { sleep 30; continue 2; }
      done
      echo "standby: none of ${toString cfg.standbyFor} idle, registering"
      exit 0
    done
  '';
  # A job killed mid-download leaves a browser directory without its binary, and puppeteer
  # fails on it for every later job instead of downloading again.
  dropBrokenBrowsers = pkgs.writeShellScript "ci-runner-drop-broken-browsers" ''
    for dir in "$HOME"/.cache/puppeteer/*/*/; do
      [ -d "$dir" ] || continue
      ${pkgs.findutils}/bin/find "$dir" -type f -perm -u+x \( -name chrome -o -name chrome-headless-shell -o -name firefox \) \
        | ${pkgs.gnugrep}/bin/grep -q . || rm -rf "$dir"
    done
  '';
  # A killed build's mounts outlive it, and deleting through one would reach the files behind it.
  removeUnmounted = pkgs.writeShellScript "ci-runner-remove-unmounted" ''
    mounts() {
      while read -r _ _ _ _ mount _; do
        case "$mount" in "$1" | "$1"/*) echo "$mount" ;; esac
      done < /proc/self/mountinfo
    }
    for path; do
      mounts "$path" | sort -r | xargs -r -d '\n' -n1 ${pkgs.util-linux}/bin/umount --lazy
      if [ -n "$(mounts "$path")" ]; then
        echo "$path is still mounted: kept"
      else
        rm -rf "$path"
      fi
    done
  '';
  # Each browser bump leaves the previous version behind; the newest stays even when unused, since an install would fetch it again.
  dropOldBrowsers = pkgs.writeShellScript "ci-runner-drop-old-browsers" ''
    drop() {
      while read -r dir; do
        ${pkgs.findutils}/bin/find "$dir" -type f -perm -u+x -atime -30 | ${pkgs.gnugrep}/bin/grep -q . || rm -rf "$dir"
      done
    }
    cd "$HOME/.cache" 2>/dev/null || exit 0
    for browser in puppeteer/*/; do
      ls -d "$browser"*/ 2>/dev/null | sort -V | head -n -1 | drop
    done
    for browser in $(ls ms-playwright 2>/dev/null | ${pkgs.gnused}/bin/sed -n 's/-[0-9]*$//p' | sort -u); do
      ls -d ms-playwright/"$browser"-[0-9]*/ | sort -V | head -n -1 | drop
    done
  '';
  upgrade = ''
    set -euo pipefail
    state=/var/lib/ci-runner-upgrade
    mkdir -p "$state"
    token=$(cat ${cfg.tokenFile})
    export NIX_CONFIG="access-tokens = github.com=$token"
    # Busy when a job runs here or GitHub has handed it one; unknown counts as busy.
    busy() {
      local unit=$1 user name
      user=$(systemctl show -p User --value "$unit")
      name="${config.networking.hostName}-''${user#ci-runner-}"
      pgrep -u "$user" -f Runner.Worker >/dev/null && return 0
      ${idle} "$name" && return 1
      return 0
    }
    # Up or starting, and its last run did not fail: a runner that fails before it registers
    # cycles through "starting", while ephemeral runners also restart after every clean job.
    healthy() {
      for unit in ${units}; do
        case "$(systemctl show -p ActiveState --value "$unit")/$(systemctl show -p SubState --value "$unit")" in
          active/* | activating/start-pre) ;;
          *) return 1 ;;
        esac
        [ "$(systemctl show -p Result --value "$unit")" = success ] || return 1
      done
    }

    new=$(nix build --no-link --print-out-paths --refresh \
      "${toString cfg.upgradeFlake}#nixosConfigurations.${config.networking.hostName}.config.system.build.toplevel")
    if [ "$new" != "$(readlink -f /run/current-system)" ] && [ "$new" != "$(cat "$state/refused" 2>/dev/null)" ]; then
      nix-env -p /nix/var/nix/profiles/system --set "$new"
      # Exits 4 when a unit fails to start; the health check below decides.
      "$new/bin/switch-to-configuration" switch || true
      for unit in ${units}; do busy "$unit" || systemctl restart --no-block "$unit"; done
      ok=0
      for _ in $(seq 1 10); do
        sleep 60
        if healthy; then ok=$((ok + 1)); [ "$ok" -ge 3 ] && break; else ok=0; fi
      done
      if [ "$ok" -lt 3 ]; then
        echo "runners unhealthy on $new, rolling back"
        echo "$new" > "$state/refused"
        nix-env -p /nix/var/nix/profiles/system --rollback
        /nix/var/nix/profiles/system/bin/switch-to-configuration switch || true
        for unit in ${units}; do busy "$unit" || systemctl restart --no-block "$unit"; done
        exit 1
      fi
    fi

    booted=$(readlink -f /run/booted-system/kernel)
    current=$(readlink -f /run/current-system/kernel)
    hour=$(date +%H)
    if [ "$booted" != "$current" ] && [ "$hour" -ge 3 ] && [ "$hour" -lt 5 ]; then
      for unit in ${units}; do busy "$unit" && exit 0; done
      systemctl reboot
    fi
  '';
  # A home image build holds its node_modules layer up to three times while it commits, beside another runner's build.
  minFreeGiB = 25;
  # Folders of ~/.cache a job rebuilds when they are gone; the rest holds browsers and the test ledger.
  rebuiltCaches = [
    "glasshome-gallery-build"
    "glasshome-gallery-builds"
    "glasshome-ui-drive"
    "glasshome-ui-preview"
    "glasshome/lib-dist"
    "glasshome/vitest-*"
  ];
  userOf = i: "ci-runner-${toString i}";
  homeOf = i: "/var/lib/${userOf i}";
in
{
  options.glasshome.ciRunner = {
    enable = lib.mkEnableOption "glasshome self-hosted GitHub Actions runners";

    count = lib.mkOption {
      type = lib.types.ints.between 0 9;
      default = 1;
      description = "Runners on this host; each takes one job at a time. 0 leaves the host defined with none.";
    };

    tokenFile = lib.mkOption {
      type = lib.types.path;
      description = "Fine-grained PAT, resource owner glasshome, organization permission Self-hosted runners: read and write, no repository access.";
    };

    package = lib.mkOption {
      type = lib.types.package;
      default = pkgs.github-runner;
      description = "GitHub stops queueing jobs to a runner 30 days behind the latest release; pass nixpkgs-unstable's when stable lags.";
    };

    labels = lib.mkOption {
      type = lib.types.listOf lib.types.str;
      default = [ ];
      description = "Labels beside glasshome-ci.";
    };

    standbyFor = lib.mkOption {
      type = lib.types.listOf lib.types.str;
      default = [ ];
      example = [ "ci-b-1" ];
      description = "Names of preferred runners: this host registers only while none of them is online and idle.";
    };

    memoryPerRunner = lib.mkOption {
      type = lib.types.nullOr lib.types.str;
      default = null;
      example = "4G";
      description = "MemoryMax per runner, needed once count > 1: gates size their parallelism from it. One CI job needs 3G.";
    };

    upgradeFlake = lib.mkOption {
      type = lib.types.nullOr lib.types.str;
      default = null;
      example = "github:glasshome/ci-runners";
      description = "Flake this host pulls its configuration from every 15 minutes, at the nixpkgs its lock file pins.";
    };

    blockLocalNetwork = lib.mkOption {
      type = lib.types.bool;
      default = true;
      description = "Drop outgoing traffic to private and link-local addresses except DHCP, and resolve through public DNS, so jobs reach the internet and nothing on the host's network.";
    };

    heartbeatUrlFile = lib.mkOption {
      type = lib.types.nullOr lib.types.path;
      default = null;
      description = "File holding a push-monitor URL, called every 5 minutes while every runner service is active.";
    };
  };

  config = lib.mkIf cfg.enable {
    networking.nftables.enable = lib.mkIf cfg.blockLocalNetwork true;
    networking.nftables.tables.ci-egress = lib.mkIf cfg.blockLocalNetwork {
      family = "inet";
      content = ''
        chain output {
          type filter hook output priority 0; policy accept;
          oifname "lo" accept
          ct state established,related accept
          udp dport { 67, 547 } accept
          ip daddr { 10.0.0.0/8, 172.16.0.0/12, 192.168.0.0/16, 169.254.0.0/16, 100.64.0.0/10 } drop
        }
      '';
    };
    # A LAN's global IPv6 addresses are not private ranges; GitHub and registries work over IPv4.
    networking.enableIPv6 = lib.mkIf cfg.blockLocalNetwork false;
    networking.nameservers = lib.mkIf cfg.blockLocalNetwork [
      "1.1.1.1"
      "9.9.9.9"
    ];
    networking.dhcpcd.extraConfig = lib.mkIf cfg.blockLocalNetwork "nohook resolv.conf";

    nix.settings = {
      min-free = 5 * 1024 * 1024 * 1024;
      max-free = 10 * 1024 * 1024 * 1024;
    };
    environment.systemPackages = [
      (pkgs.writeShellScriptBin "ci-status" ''
        for unit in ${units}; do
          echo "== $unit: $(systemctl is-active "$unit")"
          journalctl -u "$unit" -n 8 --no-pager -o cat
        done
        echo "== upgrade: $(systemctl show -p Result --value ci-runner-upgrade), last $(systemctl show -p ExecMainExitTimestamp --value ci-runner-upgrade)"
        journalctl -u ci-runner-upgrade -n 5 --no-pager -o cat
        [ -f /var/lib/ci-runner-upgrade/refused ] && echo "refused: $(cat /var/lib/ci-runner-upgrade/refused)"
        echo "== system: $(readlink /run/current-system)"
        df -h / | tail -1
        free -h | head -2
      '')
    ];

    virtualisation.podman.enable = true;
    systemd.user.sockets.podman.wantedBy = [ "sockets.target" ];
    virtualisation.containers = {
      registries.settings.unqualified-search-registries = [ "docker.io" ];
      # journald would take container output, and `docker logs` through the socket reads none back.
      containersConf.settings.containers.log_driver = "k8s-file";
      containersConf.settings.engine = {
        cgroup_manager = "cgroupfs";
        events_logger = "file";
      };
    };

    # The dash addon builds its arm64 image here; static QEMU is preloaded, so rootless containers need no emulator inside.
    boot.binfmt.emulatedSystems = [ "aarch64-linux" ];
    boot.binfmt.preferStaticEmulators = true;

    # oxc (knip, oxlint) reserves ~6 GiB up front and touches little; MemoryMax still caps real use.
    boot.kernel.sysctl."vm.overcommit_memory" = 1;

    # Playwright's Chromium and mise-downloaded binaries are generic Linux builds.
    programs.nix-ld.enable = true;
    programs.nix-ld.libraries = with pkgs; [
      glib
      nss
      nspr
      dbus
      expat
      atk
      at-spi2-core
      at-spi2-atk
      cups
      libdrm
      libgbm
      libxkbcommon
      libx11
      libxcomposite
      libxdamage
      libxext
      libxfixes
      libxrandr
      libxcb
      libxshmfence
      pango
      cairo
      alsa-lib
      fontconfig
      freetype
    ];

    systemd.tmpfiles.rules = map (i: "d ${homeOf i}/work 0750 ${userOf i} ci-runner -") indices;

    users.groups.ci-runner = { };
    users.users = lib.listToAttrs (
      map (i: {
        name = userOf i;
        value = {
          isSystemUser = true;
          group = "ci-runner";
          home = homeOf i;
          createHome = true;
          autoSubUidGidRange = true;
          linger = true;
        };
      }) indices
    );

    services.github-runners = lib.listToAttrs (
      map (i: {
        name = userOf i;
        value = {
          enable = true;
          url = "https://github.com/glasshome";
          name = "${config.networking.hostName}-${toString i}";
          inherit (cfg) tokenFile;
          package = runnerPackage;
          ephemeral = true;
          # The default lives under /run, a RAM-sized tmpfs that a checkout plus node_modules fills.
          workDir = "${homeOf i}/work";
          replace = true;
          user = userOf i;
          group = "ci-runner";
          extraLabels = [ "glasshome-ci" ] ++ cfg.labels;
          extraPackages = with pkgs; [
            docker
            # ldd: jdx/mise-action probes libc with it.
            glibc.bin
            # Native modules without an install script (better-sqlite3) run node-gyp on install.
            node-gyp
            gcc
            gnumake
            diffutils
            curl
            gh
            jq
            unzip
            xz
            zstd
            findutils
            gnused
            gawk
            gnugrep
            which
            procps
          ];
          extraEnvironment = {
            inherit (config.environment.variables) NIX_LD NIX_LD_LIBRARY_PATH;
            # mise compiles every tool from source on NixOS by default; nix-ld runs its prebuilt ones.
            MISE_ALL_COMPILE = "false";
            # Podman's default OCI format drops HEALTHCHECK.
            BUILDAH_FORMAT = "docker";
            HOME = homeOf i;
          }
          # dash's gates skip their network namespace only where no host address can change under a browser.
          // lib.optionalAttrs cfg.blockLocalNetwork {
            NETWORK_DOOR_ABSENT = "IPv6 is off and containers are rootless Podman, so no host address changes; the sandbox restricts namespaces";
          };
          # Registration fails on any network blip; an unattended host retries forever.
          serviceOverrides = import ./sandbox.nix { home = homeOf i; } // {
            Restart = lib.mkForce "always";
            # Also the gap after every clean job, while the next one queues.
            RestartSec = "5s";
            # A bind mount on workDir makes it a different mount than the bun cache in the runner's home, so link(2) returns EXDEV and bun copies every package; ReadWritePaths already covers it.
            BindPaths = lib.mkForce [ ];
            # The module denies capset; Chromium's zygote calls it to drop capabilities and cannot fork
            # without it. Granting it adds nothing: the bounding set is empty and NoNewPrivileges holds.
            SystemCallFilter = lib.mkAfter [ "capset" ];
            # The module's 0066 makes checkouts owner-only; COPY keeps that, and a non-root
            # process in the image cannot read its own source. Hosted runners use 0022.
            UMask = lib.mkForce "0022";
          }
          // lib.optionalAttrs (cfg.memoryPerRunner != null) { MemoryMax = cfg.memoryPerRunner; };
        };
      }) indices
    );

    systemd.services = lib.mkMerge [
      (lib.listToAttrs (
        map (i: {
          name = "github-runner-${userOf i}";
          value = {
            startLimitIntervalSec = 0;
            # A switch must not kill a running job; ci-runner-upgrade restarts idle runners itself.
            restartIfChanged = false;
            serviceConfig = lib.mkMerge [
              # After the module's own steps: a first start has no token file yet, and the sandbox mounts it.
              {
                # Ephemeral runners restart after every job, so this frees space before each one.
                ExecStartPre = lib.mkAfter [
                  dropBrokenBrowsers
                  "-+${pkgs.systemd}/bin/systemctl start ci-runner-prune-${toString i}.service"
                  "-+${pkgs.systemd}/bin/systemctl start ci-runner-reclaim.service"
                ];
                TimeoutStartSec = lib.mkDefault "15min";
              }
              (lib.mkIf (cfg.standbyFor != [ ]) {
                ExecStartPre = lib.mkBefore [ "+${standby}" ];
                TimeoutStartSec = "infinity";
              })
            ];
          };
        }) indices
      ))
      (lib.mkIf (cfg.upgradeFlake != null) {
        ci-runner-upgrade = {
          description = "Pull this host's configuration, switch, and roll back if the runners break";
          after = [ "network-online.target" ];
          wants = [ "network-online.target" ];
          restartIfChanged = false;
          unitConfig.X-StopOnRemoval = false;
          serviceConfig.Type = "oneshot";
          path = [
            config.nix.package
            pkgs.curl
            pkgs.jq
            pkgs.coreutils
            pkgs.procps
            pkgs.systemd
          ];
          script = upgrade;
        };
      })
      (lib.listToAttrs (
        map (i: {
          name = "ci-runner-prune-${toString i}";
          value = {
            description = "Prune ${userOf i}'s Podman store and package caches";
            serviceConfig = {
              Type = "oneshot";
              User = userOf i;
              WorkingDirectory = homeOf i;
            };
            environment.HOME = homeOf i;
            path = [
              pkgs.coreutils
              pkgs.findutils
              pkgs.procps
            ];
            script = ''
              busy() { pgrep -u ${userOf i} -f Runner.Worker >/dev/null; }
              low() { free=$(df --output=avail -B1G / | tail -1 | tr -d ' '); [ "$free" -lt ${toString minFreeGiB} ]; }
              # In the user's namespace: a build's files can belong to its container's users, or refuse their owner.
              remove() {
                xargs -0r env XDG_RUNTIME_DIR="/run/user/$(id -u)" PATH="/run/wrappers/bin:$PATH" \
                  ${podman}/bin/podman unshare ${removeUnmounted} || true
              }
              if busy; then
                echo "a job is running: nothing pruned"
                exit 0
              fi

              # No job runs, so a container, a build's working container or its temporary files were left by a killed one.
              ${docker}/bin/docker rm --all --force --volumes || true
              find /var/tmp -maxdepth 1 -user ${userOf i} ! -name 'buildah-cache-*' \
                \( -name 'container_images_*' -o -name 'buildah*' -o -name 'libpod_builder*' -o -name 'auth.json.*' \) -print0 | remove
              # Untagged images only: until= reads an image's build date, which for a pulled image is weeks old on its first day here.
              ${docker}/bin/docker system prune --force --build --filter until=72h
              ${docker}/bin/docker volume prune --force

              ${dropOldBrowsers}
              find /var/tmp -maxdepth 1 -user ${userOf i} -name 'buildah-cache-*' -mtime +7 -print0 | remove
              find ${homeOf i}/.cache/glasshome -mindepth 2 -maxdepth 2 -path '*/vitest-*/*' -mtime +3 -exec rm -rf {} + 2>/dev/null || true
              find ${homeOf i}/.bun/install/cache -mindepth 1 -maxdepth 1 -atime +30 -exec rm -rf {} + 2>/dev/null || true

              # Cheapest first: a build cache costs seconds to rebuild, the pulled images gigabytes to download.
              if low && ! busy; then
                echo "''${free}G free, under ${toString minFreeGiB}G: pruning the build caches"
                ${docker}/bin/docker system prune --force
                rm -rf ${lib.concatMapStringsSep " " (dir: "${homeOf i}/.cache/${dir}") rebuiltCaches}
                find /var/tmp -maxdepth 1 -user ${userOf i} -name 'buildah-cache-*' -print0 | remove
              fi
              if low && ! busy; then
                echo "''${free}G free, still under ${toString minFreeGiB}G: pruning the whole store"
                ${docker}/bin/docker system prune --all --force
              fi
            '';
          };
        }) indices
      ))
      {
        ci-runner-reclaim = {
          description = "Prune idle runners, largest first, until the disk is above the floor";
          serviceConfig.Type = "oneshot";
          path = [
            pkgs.coreutils
            pkgs.procps
            pkgs.systemd
          ];
          # Each runner prunes only its own files, so those of runners that sat idle fill the disk under a busy one.
          script = ''
            freeGiB() { df --output=avail -B1G / | tail -1 | tr -d ' '; }
            [ "$(freeGiB)" -ge ${toString minFreeGiB} ] && exit 0
            for i in $(for i in ${toString indices}; do
                echo "$(du -xsc /var/lib/ci-runner-$i/{.local/share/containers,.cache} 2>/dev/null | tail -1 | cut -f1) $i"
              done | sort -rn | cut -d' ' -f2); do
              [ "$(freeGiB)" -ge ${toString minFreeGiB} ] && exit 0
              pgrep -u ci-runner-$i -f Runner.Worker >/dev/null && continue
              echo "$(freeGiB)G free, under ${toString minFreeGiB}G: pruning ci-runner-$i's store"
              systemctl start ci-runner-prune-$i.service || true
            done
            [ "$(freeGiB)" -ge ${toString minFreeGiB} ] ||
              echo "$(freeGiB)G free, still under ${toString minFreeGiB}G with every idle runner pruned: a job may run out of disk"
          '';
        };
      }
      (lib.mkIf (cfg.heartbeatUrlFile != null) {
        ci-runner-heartbeat = {
          description = "Report that every CI runner on this host is up";
          serviceConfig.Type = "oneshot";
          script = ''
            for i in ${toString indices}; do
              ${pkgs.systemd}/bin/systemctl is-active --quiet "github-runner-ci-runner-$i" || exit 0
            done
            ${pkgs.curl}/bin/curl -fsS -m 10 "$(cat ${cfg.heartbeatUrlFile})" >/dev/null
          '';
        };
      })
    ];

    systemd.timers = lib.mkMerge [
      (lib.mkIf (cfg.upgradeFlake != null) {
        ci-runner-upgrade = {
          wantedBy = [ "timers.target" ];
          timerConfig = {
            OnBootSec = "2m";
            OnUnitInactiveSec = "15m";
            RandomizedDelaySec = "2m";
          };
        };
      })
      (lib.mkIf (cfg.heartbeatUrlFile != null) {
        ci-runner-heartbeat = {
          wantedBy = [ "timers.target" ];
          timerConfig = {
            OnBootSec = "2m";
            OnUnitActiveSec = "5m";
          };
        };
      })
    ];
  };
}
