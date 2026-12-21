{
  config,
  lib,
  pkgs,
  ...
}:

let
  cfg = config.services.cryptpad;

  inherit (lib)
    mkIf
    mkMerge
    mkOption
    strings
    types
    ;

  # cryptpad >= 2026.10.0 splits its config into config.js (CRYPTPAD_CONFIG)
  # and infra.js (CRYPTPAD_CONFIG_INFRA). Drop nulls recursively: an explicit
  # null crashes the server ("maxWorkers": null passes its typeof === 'object'
  # check). Lists keep their structure: node indices are significant.
  filterNulls =
    x:
    if lib.isAttrs x then
      lib.mapAttrs (_: filterNulls) (lib.filterAttrs (_: v: v != null) x)
    else if lib.isList x then
      map filterNulls x
    else
      x;

  cryptpadConfigFile = builtins.toFile "cryptpad_config.js" ''
    module.exports = ${builtins.toJSON (filterNulls cfg.settings)}
  '';

  origin = cfg.infra.public.origin;
  # new URL() throws on a missing sandboxOrigin; default to the main origin
  sandboxOrigin =
    if cfg.infra.public.sandboxOrigin == null then origin else cfg.infra.public.sandboxOrigin;

  cryptpadInfraFile = builtins.toFile "cryptpad_infra.js" ''
    module.exports = ${builtins.toJSON infraConfig}
  '';

  infraConfig = filterNulls (
    cfg.infra
    // {
      public = cfg.infra.public // {
        inherit sandboxOrigin;
      };
    }
  );

  mainDomain = strings.removePrefix "https://" origin;
  sandboxDomain = strings.removePrefix "https://" sandboxOrigin;

  # nodes with an url are hosted elsewhere
  localNodes = builtins.filter (node: node.url == null) (
    cfg.infra.front ++ cfg.infra.core ++ cfg.infra.storage
  );

  loopbackAddresses = [
    "127.0.0.1"
    "::1"
    "localhost"
  ];

  bindPorts = lib.unique (
    [
      cfg.infra.public.httpPort
    ]
    ++ lib.optional (cfg.infra.public.httpSafePort != null) cfg.infra.public.httpSafePort
    ++ map (node: node.port) localNodes
    ++ lib.concatMap (node: lib.optional (node.wsPort != null) node.wsPort) localNodes
  );

  workerCount = types.oneOf [
    types.ints.unsigned
    # upstream accepts the string "default" to use all available cores
    types.str
  ];

  nodeType = types.submodule {
    freeformType = (pkgs.formats.json { }).type;
    options = {
      host = mkOption {
        type = types.str;
        description = "Address on which this node listens.";
      };
      port = mkOption {
        type = types.port;
        description = "Port on which this node listens.";
      };
      wsPort = mkOption {
        type = types.nullOr types.port;
        default = null;
        description = "Optional internal websocket port (used by storage nodes).";
      };
      url = mkOption {
        type = types.nullOr types.str;
        default = null;
        description = ''
          Optional URL of this node if it is hosted on a different machine.
          Nodes with an url set are not bound locally.
        '';
      };
      serverId = mkOption {
        type = types.nullOr types.str;
        default = null;
        description = "Only useful in multi-server cases.";
      };
    };
  };

  movedSettings = [
    {
      old = "httpUnsafeOrigin";
      new = "infra.public.origin";
    }
    {
      old = "httpSafeOrigin";
      new = "infra.public.sandboxOrigin";
    }
    {
      old = "httpAddress";
      new = "infra.public.httpHost";
    }
    {
      old = "httpPort";
      new = "infra.public.httpPort";
    }
    {
      old = "httpSafePort";
      new = "infra.public.httpSafePort";
    }
    {
      old = "externalWebsocketURL";
      new = "infra.public.externalWebsocketURL";
    }
    {
      old = "fileHost";
      new = "infra.public.fileHost";
    }
  ];

in
{
  options.services.cryptpad = {
    enable = lib.mkEnableOption "cryptpad";

    package = lib.mkPackageOption pkgs "cryptpad" { };

    configureNginx = mkOption {
      description = ''
        Configure Nginx as a reverse proxy for Cryptpad.
        Note that this makes some assumptions on your setup, and sets settings that will
        affect other virtualHosts running on your Nginx instance, if any.
        Alternatively you can configure a reverse-proxy of your choice.
      '';
      type = types.bool;
      default = false;
    };

    settings = mkOption {
      description = ''
        Cryptpad configuration settings, written to `config.js` and passed to
        the server through `CRYPTPAD_CONFIG`.
        See <https://github.com/cryptpad/cryptpad/blob/main/config/config.example.js> for a more extensive
        reference documentation.
        Network-related settings (origins, listening address, ports and server
        topology) live in {option}`services.cryptpad.infra` since cryptpad 2026.10.0.
        Keys set to null are omitted from the generated configuration.
        Test your deployed instance through `https://<domain>/checkup/`.
      '';
      type = types.submodule {
        freeformType = (pkgs.formats.json { }).type;
        options = {
          adminKeys = mkOption {
            type = types.listOf types.str;
            default = [ ];
            description = "List of public signing keys of users that can access the admin panel";
            example = [ "[cryptpad-user1@my.awesome.website/YZgXQxKR0Rcb6r6CmxHPdAGLVludrAF2lEnkbx1vVOo=]" ];
          };
          logToStdout = mkOption {
            type = types.bool;
            default = true;
            description = "Controls whether log output should go to stdout of the systemd service";
          };
          logLevel = mkOption {
            type = types.str;
            default = "info";
            description = "Controls log level";
          };
          blockDailyCheck = mkOption {
            type = types.bool;
            default = true;
            description = ''
              Disable telemetry. This setting is only effective if the 'Disable server telemetry'
              setting in the admin menu has been untouched, and will be ignored by cryptpad once
              that option is set either way.
              Note that due to the service confinement, just enabling the option in the admin
              menu will not be able to resolve DNS and fail; this setting must be set as well.
            '';
          };
          installMethod = mkOption {
            type = types.str;
            default = "nixos";
            description = ''
              Install method is listed in telemetry if you agree to it through the consentToContact
              setting in the admin panel.
            '';
          };
          maxWorkers = mkOption {
            type = types.nullOr (
              types.oneOf [
                types.int
                (types.attrsOf workerCount)
              ]
            );
            default = null;
            description = ''
              Maximum number of worker processes per node type, as an attribute set
              keyed by node type. The keys read by the server are `core`, `http`,
              `storage` and `storage-http` (note that upstream's config.example.js
              mistakenly lists `http-storage`). Defaults to 2 per node type when
              unset; set a node type to the string `"default"` to use all available
              cores.
              The integer form used before cryptpad 2026.10.0 is no longer
              supported and rejected by an assertion.
            '';
            example = lib.literalExpression ''
              {
                core = 2;
                http = 4;
                storage = 2;
                storage-http = 2;
              }
            '';
          };
          maxJobs = mkOption {
            type = types.nullOr (types.attrsOf workerCount);
            default = null;
            description = ''
              Maximum queue size per worker, as an attribute set keyed by node type
              (same keys as {option}`services.cryptpad.settings.maxWorkers`).
              Defaults to 10 per node type when unset.
            '';
            example = lib.literalExpression ''
              {
                core = 10;
                http = 10;
                storage = 10;
                storage-http = 10;
              }
            '';
          };
        };
      };
      default = { };
    };

    infra = mkOption {
      description = ''
        Cryptpad infrastructure configuration, written to `infra.js` and passed
        to the server through `CRYPTPAD_CONFIG_INFRA`.
        See <https://github.com/cryptpad/cryptpad/blob/main/config/infra.example.js>
        for a more extensive reference documentation.
        This covers the public origins of the instance, the listening address
        and port of the HTTP server, and the internal server topology
        (front, core and storage nodes). Keys set to null are omitted from the
        generated configuration.
      '';
      type = types.submodule {
        freeformType = (pkgs.formats.json { }).type;
        options = {
          public = mkOption {
            description = "Public origins and listening address of the instance.";
            type = types.submodule {
              freeformType = (pkgs.formats.json { }).type;
              options = {
                origin = mkOption {
                  type = types.str;
                  example = "https://cryptpad.example.com";
                  description = ''
                    Public URL of the instance (used for Content-Security-Policy).
                    This is what users will enter to load your instance.
                  '';
                };
                sandboxOrigin = mkOption {
                  type = types.nullOr types.str;
                  default = null;
                  example = "https://cryptpad-sandbox.example.com";
                  description = ''
                    URL of the sandbox domain. Apparently optional but recommended.
                    Defaults to the main origin when unset, which disables the
                    separate sandbox domain.
                  '';
                };
                httpHost = mkOption {
                  type = types.str;
                  default = "127.0.0.1";
                  description = "Address on which the Node.js HTTP server should listen";
                };
                httpPort = mkOption {
                  type = types.port;
                  default = 3000;
                  description = ''
                    Port on which the Node.js HTTP server should listen.
                    Since cryptpad 2026.10.0 the websocket endpoint
                    (`/cryptpad_websocket`) is served on this port as well.
                  '';
                };
                httpSafePort = mkOption {
                  type = types.nullOr types.port;
                  default = null;
                  description = ''
                    Optional separate port serving the sandbox origin. Only needed
                    when the main and sandbox origins share the same hostname.
                  '';
                };
                externalWebsocketURL = mkOption {
                  type = types.nullOr types.str;
                  default = null;
                  description = "Optional API server URL if hosted on a different domain (ws and http)";
                };
                fileHost = mkOption {
                  type = types.nullOr types.str;
                  default = null;
                  description = "Optional URL of the server hosting file uploads";
                };
              };
            };
            default = { };
          };
          front = mkOption {
            type = types.listOf nodeType;
            default = [
              {
                host = "127.0.0.1";
                port = 3010;
              }
            ];
            description = ''
              Front nodes, serving the public HTTP and websocket traffic.
              Add or remove nodes depending on the load of your instance.
              Overlaps in host/port lead to a server start failure.
            '';
          };
          core = mkOption {
            type = types.listOf nodeType;
            default = [
              {
                host = "127.0.0.1";
                port = 3020;
              }
            ];
            description = ''
              Core nodes, providing the internal websocket channel between all
              nodes. Add or remove nodes depending on the load of your instance.
            '';
          };
          storage = mkOption {
            type = types.listOf nodeType;
            default = [
              {
                host = "127.0.0.1";
                port = 3030;
                wsPort = 3040;
              }
            ];
            description = ''
              Storage nodes, serving blob, block, etc. `wsPort` is the internal
              websocket between storage nodes. Add or remove nodes depending on
              the load of your instance.
            '';
          };
        };
      };
      default = { };
    };
  };

  config = mkIf cfg.enable (mkMerge [
    {
      assertions = [
        {
          assertion = !(builtins.isInt cfg.settings.maxWorkers);
          message = ''
            services.cryptpad.settings.maxWorkers: the integer form is no longer
            supported since cryptpad 2026.10.0; use an attribute set keyed by
            node type instead, for example { http = 4; }.
          '';
        }
        {
          assertion = !(builtins.hasAttr "websocketPort" cfg.settings);
          message = ''
            services.cryptpad.settings.websocketPort was removed in cryptpad
            2026.10.0: the websocket endpoint is now served on
            services.cryptpad.infra.public.httpPort.
          '';
        }
        # upstream derives httpSafePort from the sandbox origin; if it equals
        # httpPort the http node dies with EADDRINUSE (upstream bug)
        {
          assertion = sandboxOrigin != origin || builtins.match ".*://[^/:]+:[0-9]+.*" origin == null;
          message = ''
            services.cryptpad.infra.public.origin carries an explicit port
            while the sandbox origin defaults to it: the server would derive
            httpSafePort equal to httpPort and fail to start with
            EADDRINUSE. Set services.cryptpad.infra.public.sandboxOrigin
            explicitly, or remove the port from the origin URL.
          '';
        }
        {
          assertion =
            cfg.infra.public.httpSafePort == null || cfg.infra.public.httpSafePort != cfg.infra.public.httpPort;
          message = ''
            services.cryptpad.infra.public.httpSafePort must differ from
            services.cryptpad.infra.public.httpPort, otherwise the server
            fails to start with EADDRINUSE.
          '';
        }
      ]
      ++ map (moved: {
        assertion = !(builtins.hasAttr moved.old cfg.settings);
        message = ''
          services.cryptpad.settings.${moved.old} moved to
          services.cryptpad.${moved.new} in cryptpad 2026.10.0.
        '';
      }) movedSettings;

      systemd.services.cryptpad = {
        description = "Cryptpad service";
        wantedBy = [ "multi-user.target" ];
        after = [ "network.target" ];
        serviceConfig = {
          BindReadOnlyPaths = [
            cryptpadConfigFile
            cryptpadInfraFile
            # apparently needs proc for workers management
            "/proc"
            "/dev/urandom"
          ];
          DynamicUser = true;
          Environment = [
            "CRYPTPAD_CONFIG=${cryptpadConfigFile}"
            "CRYPTPAD_CONFIG_INFRA=${cryptpadInfraFile}"
            "HOME=%S/cryptpad"
          ];
          ExecStart = lib.getExe cfg.package;
          Restart = "always";
          StateDirectory = "cryptpad";
          WorkingDirectory = "%S/cryptpad";
          # security way too many numerous options, from the systemd-analyze security output
          # at end of test: block everything except
          # - SystemCallFiters=@resources is required for node
          # - MemoryDenyWriteExecute for node JIT
          # - RestrictAddressFamilies=~AF_(INET|INET6) / PrivateNetwork to bind to sockets
          # - IPAddressDeny likewise allow localhost if binding to localhost or any otherwise
          # - PrivateUsers somehow service doesn't start with that
          # - DeviceAllow (char-rtc r added by ProtectClock)
          AmbientCapabilities = "";
          CapabilityBoundingSet = "";
          DeviceAllow = "";
          LockPersonality = true;
          NoNewPrivileges = true;
          PrivateDevices = true;
          PrivateTmp = true;
          ProcSubset = "pid";
          ProtectClock = true;
          ProtectControlGroups = true;
          ProtectHome = true;
          ProtectHostname = true;
          ProtectKernelLogs = true;
          ProtectKernelModules = true;
          ProtectKernelTunables = true;
          ProtectProc = "invisible";
          ProtectSystem = "strict";
          RemoveIPC = true;
          RestrictAddressFamilies = [
            "AF_INET"
            "AF_INET6"
          ];
          RestrictNamespaces = true;
          RestrictRealtime = true;
          RestrictSUIDSGID = true;
          RuntimeDirectoryMode = "700";
          SocketBindAllow = map (port: "tcp:${toString port}") bindPorts;
          SocketBindDeny = [ "any" ];
          StateDirectoryMode = "0700";
          SystemCallArchitectures = "native";
          SystemCallFilter = [
            "@pkey"
            "@system-service"
            # /!\ order matters: @privileged contains @chown, so we need
            # @privileged negated before we re-list @chown for libuv copy
            "~@privileged"
            "~@chown:EPERM"
            "~@keyring"
            "~@memlock"
            "~@resources"
            "~@setuid"
            "~@timer"
          ];
          UMask = "0077";
        };
        confinement = {
          enable = true;
          binSh = null;
          mode = "chroot-only";
        };
      };
    }
    # block external network access if not phoning home and
    # binding to localhost (default)
    (mkIf
      (
        cfg.settings.blockDailyCheck
        && (builtins.elem cfg.infra.public.httpHost loopbackAddresses)
        && (builtins.all (node: builtins.elem node.host loopbackAddresses) localNodes)
      )
      {
        systemd.services.cryptpad = {
          serviceConfig = {
            IPAddressAllow = [ "localhost" ];
            IPAddressDeny = [ "any" ];
          };
        };
      }
    )
    # .. conversely allow DNS & TLS if telemetry is explicitly enabled
    (mkIf (!cfg.settings.blockDailyCheck) {
      systemd.services.cryptpad = {
        serviceConfig = {
          BindReadOnlyPaths = [
            "-/etc/resolv.conf"
            "-/run/systemd"
            "/etc/hosts"
            "${config.security.pki.caBundle}:/etc/ssl/certs/ca-certificates.crt"
          ];
        };
      };
    })

    (mkIf cfg.configureNginx {
      assertions = [
        {
          assertion = strings.hasPrefix "https://" origin;
          message = "services.cryptpad.infra.public.origin must start with https://";
        }
        {
          assertion =
            cfg.infra.public.sandboxOrigin == null
            || strings.hasPrefix "https://" cfg.infra.public.sandboxOrigin;
          message = "services.cryptpad.infra.public.sandboxOrigin must start with https:// (or be unset)";
        }
      ];
      services.nginx = {
        enable = true;
        recommendedTlsSettings = true;
        recommendedProxySettings = true;
        recommendedOptimisation = true;
        recommendedGzipSettings = true;

        virtualHosts = mkMerge [
          {
            "${mainDomain}" = {
              serverAliases = lib.optionals (
                cfg.infra.public.sandboxOrigin != null && sandboxDomain != mainDomain
              ) [ sandboxDomain ];
              enableACME = lib.mkDefault true;
              forceSSL = true;
              locations."/" = {
                proxyPass = "http://${cfg.infra.public.httpHost}:${toString cfg.infra.public.httpPort}";
                extraConfig = ''
                  client_max_body_size 150m;
                '';
              };
              # websocket moved to httpPort in 2026.10.0
              locations."/cryptpad_websocket" = {
                proxyPass = "http://${cfg.infra.public.httpHost}:${toString cfg.infra.public.httpPort}";
                proxyWebsockets = true;
              };
            };
          }
        ];
      };
    })
  ]);
}
