{lib, pkgs, ...}: with lib;
let
  moduleName = "nixunits";

  # SRC[:DST[:OPTS]] -> --bind[-ro]=SRC:DST[:OPTS]
  # (nspawn has no "ro" bind option: read-only needs --bind-ro=)
  # nixunits extension: owneridmap=UID, UID being the owner of DST inside the
  # container. nspawn only gets "owneridmap"; start-pre creates DST with that
  # owner (see bindOwner), nspawn maps it to the host owner of SRC.
  bindOwnerUid = o: let m = builtins.match "owneridmap=([0-9]+)" o; in
    if m == null then null else head m;
  bindParts = b: let
    parts = splitString ":" b;
    src = elemAt parts 0;
  in {
    inherit src;
    dst = if length parts > 1 then elemAt parts 1 else src;
    opts = if length parts > 2 then splitString "," (elemAt parts 2) else [];
  };
  bindArg = b: let
    inherit (bindParts b) src dst opts;
    ro = elem "ro" opts;
    rest = map (o: if bindOwnerUid o != null then "owneridmap" else o)
      (filter (o: o != "ro") opts);
  in "--bind${optionalString ro "-ro"}=${src}:${dst}"
     + optionalString (rest != []) ":${concatStringsSep "," rest}";
  # "DST=UID" for a bind declared with owneridmap=UID, null otherwise
  bindOwner = b: let
    inherit (bindParts b) dst opts;
    uids = filter (u: u != null) (map bindOwnerUid opts);
  in if uids == [] then null else "${dst}=${head uids}";
  unitConf = name: "${pathContainers}/${name}/unit.conf";
  pathRoot = name: "${pathContainers}/${name}/root";
  pathContainers = "${pathVar}/containers";
  pathVar = "/var/lib/${moduleName}";

  assertions = {cfg, name}: [
    {
      assertion = !strings.hasInfix "_" name;
      message = ''
        Names containing underscores are not allowed. Please rename container '${name}'
      '';
    }
    {
      # these settings would be applied to the host network namespace
      assertion = !cfg.network.host || (
        cfg.network.interfaces == {} && cfg.network.netns_path == ""
        && cfg.network.nft == "" && cfg.network.ip4route == "" && cfg.network.ip6route == "");
      message = ''
        Container '${name}': network.host cannot be combined with
        network.interfaces, netns_path, nft, ip4route or ip6route.
      '';
    }
  ];

  cfgUnit = name: cfg: security.cfgValid cfg;

  configExtra = {config, ...}: let
  in {
    boot = {
      isContainer = true;
      postBootCommands = ''
        ${pkgs.libcap}/bin/capsh --print
        ln -sf ${pkgs.bashInteractive}/bin/bash /bin/bash
      '';
    };
    environment = {
      # etc."resolv.conf".text = builtins.readFile /etc/resolv.conf;
      systemPackages = with pkgs; [
        jq
      ];
    };
    networking = {
      resolvconf.enable = false;
      useDHCP = false;
    };
    nixpkgs = { inherit pkgs; };
    services.nscd.enable = false;
    system = {
      activationScripts.specialfs = mkForce "";
      nssModules = mkForce [];
      stateVersion = lib.mkDefault config.system.nixos.release;
    };
    systemd = {
      coredump.enable = false;
      oomd.enable = false;
      package = pkgs.systemdMinimal;
      services."wait-net-ready" = {
        description = "Wait network ready";
        enable = true;
        serviceConfig = let
          waitNetReady = pkgs.writeShellScript "wait-net-ready.sh" ''
            set -eu
            # while filepath=$(${pkgs.inotify-tools}/bin/inotifywait -e create --format '%w%f' /run); do
            while ! [ -f "/run/net-ready" ];do
                sleep 0.1
            done
            echo "###"
            echo "### Network ready"
            while true; do
                res=$(${pkgs.iproute2}/bin/ip -6 -j addr | ${pkgs.jq}/bin/jq -r '
                  .[]
                  | select(
                      (.proto_down | not)
                      and any(.addr_info[]?; .tentative==true and (.dadfailed | not))
                    )
                  | .ifname
                ')

                [ -z "$res" ] && break
                sleep 1
            done
            # A duplicate address stays "tentative" forever: report it, don't wait
            ${pkgs.iproute2}/bin/ip -6 -j addr | ${pkgs.jq}/bin/jq -r '
              .[] | .ifname as $i | .addr_info[]? | select(.dadfailed == true)
              | "WARNING: duplicate IPv6 address (DAD failed): \(.local)/\(.prefixlen) on \($i)"
            '
            sleep 2

            ${pkgs.iproute2}/bin/ip a
            rm -f /run/net-ready
          '';
        in {
          ExecStart = "${waitNetReady}";
          # stay active: restarting a service that wants this unit must not
          # run it again (/run/net-ready is gone, it would wait forever)
          RemainAfterExit = true;
          Type = "oneshot";
        };
      };
      suppressedSystemUnits = [
        "console-getty.service"
        "dbus-org.freedesktop.login1.service"
        "logrotate-checkconf.service"
        "run-initramfs.mount"
        "systemd-bootctl@.service"
        "systemd-bootctl.socket"
        "systemd-hibernate-clear.service"
        "systemd-logind.service"
        "systemd-nspawn.service"
        "systemd-nspawn@.service"
        "systemd-user-sessions.service"
      ];
      targets = let
        wrr =  {
          after = [ "wait-net-ready.service" ];
          wants = [ "wait-net-ready.service" ];
        };
      in {
        network-pre = wrr;
        network-online = wrr;
      };
    };
  };

  _conf_unit = name: cfg: let
      interfaces = cfg.network.interfaces or {};

      isNetNS = cfg ? network && cfg.network ? netns_path && cfg.network.netns_path != "";
      # No interface, no namespace path: private network (loopback only),
      # unless the host network is explicitly requested (network.host)
      isNetPriv = interfaces == {} && !isNetNS && !cfg.network.host;

      isVeth = iface: iface.hostIp4 or "" != "" || iface.hostIp6 or "" != "";
      vethEnabled = builtins.any isVeth (builtins.attrValues interfaces);
      nonVethIfaces = (lib.filterAttrs (_: iface: !isVeth iface) interfaces);

      extraFile =
        if cfg.extra != ""
        then pkgs.writeText "${name}-extra.sh" cfg.extra
        else null;
      nftFile =
        if cfg.network ? nft && cfg.network.nft != ""
        then pkgs.writeText "${name}-ruleset.nft" cfg.network.nft
        else null;
      sysctlFile =
        if cfg ? sysctl && cfg.sysctl != ""
        then pkgs.writeText "${name}-sysctl" cfg.sysctl
        else null;
  in {
    name = "${moduleName}/${name}.conf";
    value = {
      text = ''
        NSPAWN_ARGS="${
          optionalString (cfg.nspawnArgs != [])
            (concatStringsSep " " cfg.nspawnArgs)
          + optionalString (isNetNS) " --network-namespace-path=${cfg.network.netns_path}"
          + optionalString (isNetPriv) " --private-network"
          + optionalString (vethEnabled) " --network-veth"
          + lib.concatStringsSep " " (
            lib.mapAttrsToList
              (name: iface:
                let
                  mv = iface.macvlan;
                  n_ =
                    if mv != null && mv.vrid != ""
                    then "mv-${name}-${mv.vrid}"
                    else if mv != null
                    then "mv-${name}"
                    else name;
                in
                " --network-interface=${n_}"
                + lib.optionalString (mv != null) " --network-interface=${name}"
              )
              nonVethIfaces
          )
        } --overlay-ro=/var/lib/nixunits/store/default/root/nix/store/:/var/lib/nixunits/containers/${name}/root/nix/store:/nix/store"
        ${lib.concatStringsSep "\n" (
          lib.mapAttrsToList
            (name: iface: let
              mv = iface.macvlan;
                mv_eth = (
                  if mv != null then
                    (if mv.vrid != "" then
                      "mv-${name}-${mv.vrid}"
                    else
                      "mv-${name}")
                  else "") ;
                mv_ip4 = (if mv != null && mv.ip4 != "" then mv.ip4 else "");
                mv_ip6 = (if mv != null && mv.ip6 != "" then mv.ip6 else "");
                mv_vrid = (if mv != null && mv.vrid != "" then mv.vrid else "");
              in ''
                  NIXUNITS__ETH__${name}__HOST_IP4=${iface.hostIp4}
                  NIXUNITS__ETH__${name}__HOST_IP6=${iface.hostIp6}
                  NIXUNITS__ETH__${name}__IP4=${iface.ip4}
                  NIXUNITS__ETH__${name}__IP6=${iface.ip6}
                  NIXUNITS__ETH__${name}__MV=${mv_eth}
                  NIXUNITS__ETH__${name}__MV_IP4=${mv_ip4}
                  NIXUNITS__ETH__${name}__MV_IP6=${mv_ip6}
                  NIXUNITS__ETH__${name}__MV_VRID=${mv_vrid}
                  NIXUNITS__ETH__${name}__OVS_BRIDGE=${iface.ovs.bridge}
                  NIXUNITS__ETH__${name}__OVS_VLAN=${toString iface.ovs.vlan}
                '')
                cfg.network.interfaces
        )}
        IP4ROUTE=${cfg.network.ip4route}
        IP6ROUTE=${cfg.network.ip6route}
        NAME=${name}
        BIND_OWNERS="${concatStringsSep " " (filter (o: o != null) (map bindOwner cfg.bind))}"
        ${optionalString (extraFile != null) "EXTRA_FILE=${extraFile}"}
        ${optionalString (nftFile != null) "NFT_FILE=${nftFile}"}
        ${optionalString (cfg.preCheckNetReadyScript != null) "CHECK_NET_READY=${cfg.preCheckNetReadyScript}"}
        ${optionalString (sysctlFile != null) "SYSCTL_FILE=${sysctlFile}"}
        SYSTEM_PATH=${cfg.config.system.build.toplevel}
      '';
    };
  };

  conf = cfg: {
    environment.etc = mapAttrs' _conf_unit cfg;
  };

  security = import ./security.nix {inherit lib;};

in with lib; {
  inherit conf unitConf moduleName pathContainers pathRoot pathVar;
  options = {
    nixunits = mkOption {
      type = types.attrsOf (types.submodule (
        { config, options, name, ... }: {
          config = {
            nspawnArgs = (security.flags config.caps_allow) ++ [
              "--link-journal=host"
            ] ++ (map bindArg config.bind);
            # path = config.config.system.build.toplevel;
          };
          options = {
            autoStart = mkOption {
              default = false;
              description = ''
                Whether the container is automatically started at boot-time.
              '';
              type = types.bool;
            };

            bind = mkOption {
              default = [];
              type = types.listOf types.str;
            };

            boot.isContainer = mkOption {
              type = types.bool;
              default = true;
            };

            caps_allow = mkOption {
              default = [];
              type = types.listOf types.str;
            };

            config = mkOption {
              description = ''
                A specification of the desired configuration of this
                container, as a NixOS module.
              '';
              type = mkOptionType {
                name = "Toplevel NixOS config";
                merge = loc: defs: (import "${toString config.nixpkgs}/nixos/lib/eval-config.nix" {
                  inherit (config) specialArgs;
                  modules = [
                    configExtra
                    { config.assertions = (assertions {inherit name;cfg=config;}); }
                    {
                      options.systemdDeps = lib.mkOption {
                        type = lib.types.listOf lib.types.str;
                        default = [];
                      };
                    }
                  ] ++ (map (x: cfgUnit name x.value) defs);
                  prefix = [ moduleName name ];

                  # The system is inherited from the host above.
                  # Set it to null, to remove the "legacy" entrypoint's non-hermetic default.
                  system = null;
                }).config;
              };
            };

            extra  = mkOption {
              default = "";
              type = types.str;
            };

            nspawnArgs = mkOption {
              default = [];
              description = ''
                Extra flags passed to the systemd-nspawn command.
                See systemd-nspawn(1) for details.
              '';
              example = [ "--drop-capability=CAP_SYS_CHROOT" ];
              type = types.listOf types.str;
            };

            network = mkOption {
              default = {};
              type = with types; submodule {
                options = {
                  interfaces = mkOption {
                    default = {};
                    type = attrsOf (submodule {
                      options = {
                        hostIp4 = mkOption {
                          default = "";
                          type = str;
                        };
                        hostIp6 = mkOption {
                          default = "";
                          type = str;
                        };
                        ip4 = mkOption {
                          default = "";
                          type = str;
                        };
                        ip6 = mkOption {
                          default = "";
                          type = str;
                        };
                        macvlan = mkOption {
                          default = null;
                          type = nullOr (submodule {
                            options = {
                              ip4 = mkOption {
                                default = "";
                                type = str;
                              };
                              ip6 = mkOption {
                                default = "";
                                type = str;
                              };
                              vrid = mkOption {
                                default = "";
                                type = str;
                              };
                            };
                          });
                        };
                        ovs = mkOption {
                          default = {};
                          type = submodule {
                            options = {
                              bridge = mkOption {
                                default = "";
                                type = str;
                              };
                              vlan = mkOption {
                                default = 0;
                                type = int;
                              };
                            };
                          };
                        };
                      };
                    });
                  };
                  host = mkOption {
                    default = false;
                    description = ''
                      Share the network namespace of the host (no private
                      network). Without it, a container with no interface
                      only has a loopback.
                    '';
                    type = bool;
                  };
                  ip4route = mkOption {
                    default = "";
                    type = str;
                  };
                  ip6route = mkOption {
                    default = "";
                    type = str;
                  };
                  netns_path = mkOption {
                    default = "";
                    type = str;
                  };
                  nft = mkOption {
                    default = "";
                    type = str;
                  };
                };
              };
            };

            nixpkgs = mkOption {
              default = pkgs.path;
              defaultText = literalExpression "pkgs.path";
              description = ''
                A path to the nixpkgs that provide the modules, pkgs and lib for evaluating the container.

                To only change the `pkgs` argument used inside the container modules,
                set the `nixpkgs.*` options in the container {option}`config`.
                Setting `config.nixpkgs.pkgs = pkgs` speeds up the container evaluation
                by reusing the system pkgs, but the `nixpkgs.config` option in the
                container config is ignored in this case.
              '';
              type = types.path;
            };

            nix_service_file = mkOption {
              type = str;
            };

            preCheckNetReadyScript  = mkOption {
              default = null;
              type = types.nullOr types.str;
            };

            properties = mkOption {
              type = types.attrs;
              default = {};
              description = "";
            };

            specialArgs = mkOption {
              default = {};
              description = ''
                A set of special arguments to be passed to NixOS modules.
                This will be merged into the `specialArgs` used to evaluate
                the NixOS configurations.
              '';
              type = types.attrsOf types.unspecified;
            };
            sysctl = mkOption {
              default = "";
              type = types.str;
            };
          };
        }));

      default = {};
      description = ''
        A set of NixOS system configurations to be run as lightweight containers.
        Each container appears as a service `nixunits@«name»`
        on the host system, allowing it to be started and stopped via
        {command}`systemctl`.
      '';
    };
  };
}
