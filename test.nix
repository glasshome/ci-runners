# Runs what the image workflows do, as a runner user under the runner
# service's own systemd hardening, offline.
{ pkgs, ... }:
let
  base = pkgs.dockerTools.buildImage {
    name = "probe-base";
    tag = "latest";
    copyToRoot = [ pkgs.busybox ];
    config.Cmd = [ "/bin/sh" ];
  };
  context = pkgs.runCommand "probe-context" { } ''
    mkdir -p $out/apps/one $out/apps/two
    echo one > $out/apps/one/package.json
    echo two > $out/apps/two/package.json
    echo ok > $out/index.html
    cat > $out/Dockerfile <<'EOF'
    # syntax=docker/dockerfile:1.7-labs
    FROM localhost/probe-base:latest
    COPY --parents apps/*/package.json /srv/
    RUN --mount=type=cache,target=/var/cache/probe touch /var/cache/probe/hit && test -f /srv/apps/two/package.json
    COPY index.html /www/index.html
    HEALTHCHECK --interval=30s CMD wget -q -O - http://127.0.0.1:8080/ || exit 1
    CMD ["httpd", "-f", "-p", "8080", "-h", "/www"]
    EOF
  '';
  probe = pkgs.writeShellScript "probe" ''
    set -euxo pipefail
    ${pkgs.chromium}/bin/chromium --headless --no-sandbox --disable-gpu --user-data-dir="$HOME/chromium" \
      --dump-dom 'data:text/html,<p>rendered</p>' | grep -q rendered
    docker load -i ${base}
    cp -r ${context} ctx && chmod -R u+w ctx
    docker build -t probe ctx
    docker image inspect probe | grep -q '"Healthcheck"'
    docker run -d --name published -p 127.0.0.1::8080 probe
    url="http://$(docker port published 8080 | head -n1)"
    for i in $(seq 1 30); do curl -fsS "$url/" && break; sleep 1; done
    curl -fsS "$url/" | grep -q ok
    # The container calls back to a listener on the runner side through the host gateway.
    ${pkgs.python3}/bin/python3 -u -m http.server 0 --bind 0.0.0.0 --directory ctx > callback.log 2>&1 &
    callback=$!
    for i in $(seq 1 30); do port=$(grep -oE 'port [0-9]+' callback.log | grep -oE '[0-9]+' || true); [ -n "$port" ] && break; sleep 1; done
    docker run --rm --add-host host.docker.internal:host-gateway probe wget -q -O - "http://host.docker.internal:$port/index.html" | grep -q ok
    kill "$callback"
    docker rm -f published
    # A container that exits after each job comes back on the same host port.
    port=$(${pkgs.python3}/bin/python3 -c 'import socket; s=socket.socket(); s.bind(("127.0.0.1", 0)); print(s.getsockname()[1])')
    docker run -d --name restarting --restart unless-stopped -p "127.0.0.1:$port:8080" probe sh -c 'httpd -p 8080 -h /www; sleep 3'
    for i in $(seq 1 30); do [ "$(docker inspect restarting --format '{{.RestartCount}}')" -ge 2 ] && break; sleep 1; done
    docker inspect restarting --format '{{.State.Status}} restarts={{.RestartCount}}'
    test "$(docker inspect restarting --format '{{.RestartCount}}')" -ge 2
    for i in $(seq 1 30); do curl -fsS "http://127.0.0.1:$port/" && break; sleep 1; done
    curl -fsS "http://127.0.0.1:$port/" | grep -q ok
    docker rm -f restarting
    echo token | docker login 127.0.0.1:5000 -u probe --password-stdin
    docker tag probe 127.0.0.1:5000/probe:ci
    docker push 127.0.0.1:5000/probe:ci
    curl -fsS http://127.0.0.1:5000/v2/probe/manifests/ci -H 'Accept: application/vnd.docker.distribution.manifest.v2+json' | grep -q '"mediaType"'
    if curl -fsS -m 5 http://192.168.1.1:8000/; then echo "reached the local network"; exit 1; fi
    if docker run --rm probe wget -q -T 5 -O - http://192.168.1.1:8000/; then echo "a container reached the local network"; exit 1; fi
    docker run -d --name logs probe sh -c 'echo from-the-container; sleep 30'
    sleep 3
    docker logs logs | grep -q from-the-container || { echo "docker logs returned nothing"; docker logs logs; exit 1; }
    docker rm -f logs
    touch umask-probe && [ "$(stat -c %a umask-probe)" = 644 ] || { echo "checkout files are not world-readable"; exit 1; }
    touch "$HOME/probe-passed"
  '';
in
{
  name = "ci-runner-sandbox";

  nodes.lan =
    { pkgs, ... }:
    {
      networking.firewall.allowedTCPPorts = [ 8000 ];
      systemd.services.http = {
        wantedBy = [ "multi-user.target" ];
        script = "echo ok > /tmp/index.html && exec ''${pkgs.python3}/bin/python3 -m http.server 8000 --directory /tmp";
      };
    };

  nodes.machine =
    { config, lib, ... }:
    let
      runner = config.systemd.services.github-runner-ci-runner-1;
    in
    {
      imports = [ ./module.nix ];
      virtualisation.memorySize = 4096;
      # Sparse; above the free-space floor until the test fills it.
      virtualisation.diskSize = 40960;

      glasshome.ciRunner = {
        enable = true;
        count = 2;
        tokenFile = "/dev/null";
      };
      services.dockerRegistry = {
        enable = true;
        listenAddress = "127.0.0.1";
        port = 5000;
      };
      virtualisation.containers.registries.settings.registry = [
        {
          location = "127.0.0.1:5000";
          insecure = true;
        }
      ];
      # No GitHub in the sandbox: keep the runner's unit, never start it.
      systemd.services.github-runner-ci-runner-1.wantedBy = lib.mkForce [ ];
      systemd.services.github-runner-ci-runner-2.wantedBy = lib.mkForce [ ];

      systemd.services.probe = {
        environment = runner.environment // {
          PATH = lib.mkForce runner.environment.PATH;
        };
        serviceConfig =
          builtins.removeAttrs runner.serviceConfig [
            "ExecStart"
            "ExecStartPre"
            "ExecStopPost"
            "Restart"
            "RestartForceExitStatus"
            "InaccessiblePaths"
            "WorkingDirectory"
            "BindPaths"
          ]
          // {
            Type = "oneshot";
            WorkingDirectory = "/var/lib/ci-runner-1";
            ExecStart = probe;
          };
      };
    };

  testScript =
    { nodes, ... }:
    let
      runner = nodes.machine.services.github-runners.ci-runner-1.package;
      # hashFiles() runs <runner root>/externals/node20 on runner 2.337 (the relinked copy), node24 from 2.338.
      hashNode = if pkgs.lib.versionAtLeast runner.version "2.338" then "node24" else "node20";
    in
    ''
    start_all()
    machine.succeed("${runner}/lib/externals/${hashNode}/bin/node -e 1 && test -e ${runner}/lib/github-runner/hashFiles")
    machine.wait_for_unit("multi-user.target")
    machine.succeed("test \"$(sysctl -n vm.overcommit_memory)\" = 1")
    machine.succeed("grep -qx 'flags: PF' /proc/sys/fs/binfmt_misc/aarch64-linux")
    machine.wait_for_unit("docker-registry.service")
    machine.wait_until_succeeds("test -S /run/user/$(id -u ci-runner-1)/podman/podman.sock")
    machine.succeed("systemctl start probe.service || (journalctl -u probe --no-pager | tail -60; journalctl _UID=$(id -u ci-runner-1) --no-pager | grep -iE 'restart|cleanup|conmon|error' | tail -30; exit 1)")
    machine.succeed("test -f /var/lib/ci-runner-1/probe-passed")
    uid = machine.succeed("id -u ci-runner-1").strip()
    as_runner = f"runuser -u ci-runner-1 -- env -C /var/lib/ci-runner-1 XDG_RUNTIME_DIR=/run/user/{uid} "
    free = lambda: int(machine.succeed("df --output=avail -B1G / | tail -1"))

    def killed_build():
        """A build whose process dies mid-step, as a cancelled job's does, holding 3 GB."""
        machine.succeed("mkdir -p /tmp/killed && printf 'FROM localhost/probe-base:latest\\nRUN fallocate -l 3G /left && sleep 987\\n' > /tmp/killed/Dockerfile")
        machine.succeed(f"{as_runner} sh -c 'podman build --network none /tmp/killed >/tmp/killed.log 2>&1 &'")
        machine.wait_until_succeeds("pgrep -f '[s]leep 987'")
        machine.succeed("pkill -9 -u ci-runner-1 podman; pkill -9 -f '[s]leep 987'; sleep 2")
        machine.succeed("mkdir -p /var/tmp/container_images_storage1 && chown ci-runner-1 /var/tmp/container_images_storage1")
        machine.succeed("ls -d /var/tmp/buildah[0-9]*")
        assert working_containers() > 0, "the killed build left no container, so this test proves nothing"

    def working_containers():
        return int(machine.succeed(f"{as_runner} podman ps --all --external --quiet | wc -l"))

    kept = f"{as_runner} podman image exists localhost/probe-base:latest"

    # What a killed job leaves goes; the image the next job needs stays.
    machine.succeed(f"{as_runner} podman run -d --name forgotten localhost/probe-base:latest sleep 9999")
    killed_build()
    machine.succeed("mkdir -p /var/tmp/buildah-cache-1 && chown ci-runner-1 /var/tmp/buildah-cache-1")
    # A browser version is dropped when a newer one is there and nothing ran it for a month.
    machine.succeed("runuser -u ci-runner-1 -- sh -c 'cd && for v in 9 10 11; do mkdir -p .cache/ms-playwright/chromium-$v && touch .cache/ms-playwright/chromium-$v/chrome && chmod +x .cache/ms-playwright/chromium-$v/chrome; done; touch -d \"40 days ago\" .cache/ms-playwright/chromium-9/chrome .cache/ms-playwright/chromium-11/chrome'")
    # Under a running job nothing is touched.
    machine.succeed("systemd-run --unit=job --uid=ci-runner-1 ${pkgs.bash}/bin/bash -c 'while :; do ${pkgs.coreutils}/bin/sleep 1; done' Runner.Worker")
    machine.wait_until_succeeds("pgrep -u ci-runner-1 -f Runner.Worker")
    before = working_containers()
    machine.succeed("systemctl start ci-runner-prune-1.service")
    assert working_containers() == before, "the prune touched a runner with a job"
    machine.succeed("systemctl stop job")
    machine.succeed("systemctl start ci-runner-prune-1.service")
    assert working_containers() == 0, "a killed job's containers survived the prune"
    machine.succeed(kept)
    machine.succeed("test -z \"$(ls -d /var/tmp/container_images_* /var/tmp/buildah[0-9]* /var/tmp/buildah-context-* 2>/dev/null)\" && test -d /var/tmp/buildah-cache-1")
    machine.succeed("cd /var/lib/ci-runner-1/.cache/ms-playwright && test ! -e chromium-9 && test -d chromium-10 && test -d chromium-11")

    # Under the floor only by what a killed build holds: removing that is enough.
    killed_build()
    machine.succeed(f"fallocate -l {free() - 24}G /fill")
    assert free() < 25
    machine.succeed("systemctl start ci-runner-prune-1.service")
    machine.succeed(kept)
    machine.fail("journalctl -u ci-runner-prune-1 --no-pager | grep -q 'pruning the whole store'")

    # Still under the floor after the leftovers and the build caches: the store goes too.
    machine.succeed(f"fallocate -l {free() - 15}G /fill2")
    machine.succeed("runuser -u ci-runner-1 -- sh -c 'cd && mkdir -p .cache/glasshome-ui-drive/checkout/run-aaaaaa .cache/glasshome/vitest-dash/0123 .cache/glasshome/test-results .cache/ms-playwright/chromium && touch .cache/glasshome/test-results/ledger.json'")
    machine.succeed("systemctl start ci-runner-prune-1.service")
    machine.succeed("journalctl -u ci-runner-prune-1 --no-pager | grep -q 'pruning the whole store'")
    machine.succeed("test -z \"$(runuser -u ci-runner-1 -- env XDG_RUNTIME_DIR=/run/user/$(id -u ci-runner-1) podman images -q)\"")
    # Caches a job rebuilds go too; the test ledger and the browsers stay.
    machine.succeed("test -z \"$(ls -A /var/lib/ci-runner-1/.cache/glasshome-ui-drive /var/lib/ci-runner-1/.cache/glasshome/vitest-dash 2>/dev/null | grep -v :)\"")
    machine.succeed("test -f /var/lib/ci-runner-1/.cache/glasshome/test-results/ledger.json && test -d /var/lib/ci-runner-1/.cache/ms-playwright/chromium")
    # Another runner's store, left full while it sat idle, is pruned too.
    machine.wait_until_succeeds("test -S /run/user/$(id -u ci-runner-2)/podman/podman.sock")
    machine.succeed("runuser -u ci-runner-2 -- env XDG_RUNTIME_DIR=/run/user/$(id -u ci-runner-2) podman load -i ${base}")
    machine.succeed("systemctl start ci-runner-reclaim.service")
    machine.succeed("journalctl -u ci-runner-reclaim --no-pager | grep -q \"pruning ci-runner-2's store\"")
    machine.succeed("test -z \"$(runuser -u ci-runner-2 -- env XDG_RUNTIME_DIR=/run/user/$(id -u ci-runner-2) podman images -q)\"")
    machine.succeed("test \"$(stat -c %U /var/lib/ci-runner-1/work)\" = ci-runner-1")
    machine.succeed("test -z \"$(systemctl show github-runner-ci-runner-1 -p BindPaths --value)\"")
    lan.wait_for_open_port(8000)
    lan.succeed("ip -4 addr | grep -q 192.168.1.1/")
    machine.fail("curl -fsS -m 5 http://192.168.1.1:8000/")
    machine.succeed("nft delete table inet ci-egress && curl -fsS -m 5 http://192.168.1.1:8000/ | grep -q ok")
  '';
}
