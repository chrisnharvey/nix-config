# Edit this configuration file to define what should be installed on
# your system.  Help is available in the configuration.nix(5) man page
# and in the NixOS manual (accessible by running 'nixos-help').

{
  config,
  pkgs,
  lib,
  inputs,
  ...
}:

let
  # nixpkgs-unstable, for packages that move faster than the stable release.
  # Only claude-code is allowed to be unfree here.
  pkgsUnstable = import inputs.nixpkgs-unstable {
    inherit (pkgs.stdenv.hostPlatform) system;
    config.allowUnfreePredicate = pkg: lib.getName pkg == "claude-code";
  };

  # Host <-> ipvlan-container shims. The kernel won't hairpin traffic
  # between an ipvlan parent and its children, so the host needs its own
  # ipvlan child per parent interface to reach containers on it.
  # One entry per parent interface that hosts a Docker ipvlan network
  # you need host access to/from.
  ipvlanShims = {
    # HA and friends on the LAN ipvlan network (parent br0).
    # .250 must be unused / outside the OPNsense DHCP pool.
    shim-br0 = {
      parent = "br0";
      address = "192.168.10.250/32";
      routes = [ "192.168.10.11/32" ]; # Home Assistant — or Docker's --ip-range as one block
    };

    # Uncomment and fix the subnet if containers on vlan40's ipvlan
    # network need host access:
    # shim-vlan40 = {
    #   parent = "vlan40";
    #   address = "192.168.40.250/32";
    #   routes = [ "192.168.40.0/24" ]; # or specific /32s
    # };
  };

  shimNetdevs = lib.mapAttrs' (name: shim: {
    name = "30-${name}";
    value = {
      netdevConfig = {
        Name = name;
        Kind = "ipvlan";
      };
      ipvlanConfig.Mode = "L2";
    };
  }) ipvlanShims;

  shimNetworks = lib.mapAttrs' (name: shim: {
    name = "40-${name}";
    value = {
      matchConfig.Name = name;
      address = [ shim.address ];
      routes = map (dest: { Destination = dest; }) shim.routes;
      linkConfig.RequiredForOnline = "no";
    };
  }) ipvlanShims;

  # Parent -> shim name, for attaching IPVLAN= to the parent's network unit
  shimsByParent = lib.mapAttrs' (name: shim: {
    name = shim.parent;
    value = name;
  }) ipvlanShims;

  shimFor =
    parent:
    lib.optionalAttrs (shimsByParent ? ${parent}) {
      networkConfig.IPVLAN = shimsByParent.${parent};
    };
in
{
  imports = [
    # Include the results of the hardware scan.
    ./hardware-configuration.nix
    ./filesystems.nix
    ./backup.nix
    ../../modules/services/claude-agents.nix
  ];

  # Bootloader.
  boot.loader.systemd-boot.enable = true;
  boot.loader.efi.canTouchEfiVariables = true;
  boot.kernelParams = [
    "selinux=0"
  ];
  boot.kernel.sysctl = {
    "fs.inotify.max_user_instances" = "8192";
    "fs.inotify.max_user_watches" = "1048576";
  };

  boot.supportedFilesystems = [ "zfs" ];
  boot.zfs.extraPools = [
    "data"
    "vms"
  ];
  boot.zfs.forceImportRoot = false;
  boot.zfs.requestEncryptionCredentials = false;
  services.zfs.autoScrub.enable = true;
  services.zfs.trim.enable = false;

  nix = {
    settings.experimental-features = [
      "nix-command"
      "flakes"
    ];

    settings.trusted-users = [
      "root"
      "chris"
    ];

    gc = {
      automatic = true;
      dates = "daily";
      options = "--delete-older-than 7d";
    };
  };

  # Auto upgrade
  system.autoUpgrade = {
    enable = true;
    operation = "boot";
    flake = "github:chrisnharvey/nix-config";
    dates = "20:00";
  };

  powerManagement.enable = true;
  powerManagement.powertop.enable = false;
  powerManagement.scsiLinkPolicy = "max_performance";

  services.ollama = {
    enable = true;
    package = pkgs.ollama-vulkan;
    host = "0.0.0.0";
  };

  services.claude-agents = {
    enable = true;
    package = pkgsUnstable.claude-code;
    name = "homelab";
    agentsDir = "/data/data/claude/agents";
    # Its own dataset, outside data/data, which sanoid snapshots
    tmpDir = "/data/claude-tmp";
    capacity = 50;
    permissionMode = "auto";
    defaultOwner = "chrisnharvey";
    gitName = config.home-manager.users.chris.programs.git.settings.user.name;
    gitEmail = config.home-manager.users.chris.programs.git.settings.user.email;
  };

  services.syncthing = {
    enable = true;
    guiAddress = "192.168.10.9:8384";
    user = "chris";
    dataDir = "/data/data/files/Chris/Documents";
    configDir = "/data/data/files/Chris/.config/syncthing";
  };

  services.sanoid = {
    enable = true;

    datasets = {
      "data/data" = {
        recursive = true;
        daily = 14;
        hourly = 24;
        monthly = 3;
        autosnap = true;
        autoprune = true;
      };
      "vms/data" = {
        recursive = true;
        daily = 14;
        hourly = 24;
        monthly = 3;
        autosnap = true;
        autoprune = true;
      };
    };
  };

  services.avahi = {
    enable = true;
    publish = {
      enable = true;
      addresses = true;
    };
  };

  services.cadvisor = {
    enable = true;
    port = 9090;
    listenAddress = "0.0.0.0";
    extraOptions = [
      "--disable_metrics=disk"
    ];
  };

  services.prometheus = {
    enable = false;
    exporters = {
      node.enable = true;
      zfs.enable = true;
      libvirt.enable = true;
      smartctl.enable = true;
      process = {
        enable = true;
        settings.process_names = [
          {
            name = "{{.ExeFull}}";
            cmdline = [ ".+" ];
          }
        ];
      };
    };
  };

  services.telegraf.enable = true;
  services.telegraf.extraConfig.inputs = {
    mem = { };
    processes = { };
    swap = { };
    system = { };
    zfs = {
      poolMetrics = true;
      datasetMetrics = true;
    };
    cpu = {
      percpu = true;
      totalcpu = true;
      collect_cpu_time = false;
      report_active = false;
      core_tags = false;
    };
    disk = {
      ignore_fs = [
        "tmpfs"
        "devtmpfs"
        "devfs"
        "iso9660"
        "overlay"
        "aufs"
        "squashfs"
      ];
    };
    diskio = { };
    kernel = { };
  };
  services.telegraf.extraConfig.outputs.prometheus_client = {
    listen = ":9273";
  };

  services.nfs.server.enable = true;
  services.nfs.server.exports = ''
    "/data/data/files/HomeAssistant" 192.168.10.11(rw,sync,no_subtree_check,no_root_squash)
    "/data/data/files/Share" 192.168.10.0/24(rw,sync,no_subtree_check,no_root_squash)
    "/data/data" *(rw,sync,no_subtree_check,no_root_squash)
  '';

  services.samba = {
    enable = true;
    openFirewall = true;

    settings = {
      global.security = "user";
      Share = {
        path = "/data/data/files/Share";
        browseable = "yes";
        "read only" = "no";
        "guest ok" = "no";
        "create mask" = "0644";
        "directory mask" = "0755";
        "force user" = "chris";
        "force group" = "users";
      };
      Data = {
        path = "/data/data";
        browseable = "yes";
        "read only" = "yes";
        "guest ok" = "no";
        "force user" = "chris";
        "force group" = "users";
        "write list" = "";
      };
      TimeMachine = {
        path = "/data/data/files/TimeMachine";
        browseable = "yes";
        "read only" = "no";
        "guest ok" = "no";
        "force user" = "chris";
        "force group" = "users";
        "vfs objects" = "fruit streams_xattr catia";
        "fruit:time machine" = "yes";
        "fruit:time machine max size" = "1TB";
      };
    };
  };

  services.samba-wsdd = {
    enable = true;
    openFirewall = true;
  };

  networking.hostId = "c1613a14";
  networking.hostName = "server"; # Define your hostname.

  # systemd-networkd manages all interfaces
  networking.useDHCP = false;
  networking.useNetworkd = true;

  systemd.network = {
    enable = true;

    netdevs = {
      "10-br0" = {
        netdevConfig = {
          Name = "br0";
          Kind = "bridge";
        };
      };
      "20-vlan15" = {
        netdevConfig = {
          Name = "vlan15";
          Kind = "vlan";
        };
        vlanConfig.Id = 15;
      };
      "20-vlan40" = {
        netdevConfig = {
          Name = "vlan40";
          Kind = "vlan";
        };
        vlanConfig.Id = 40;
      };
      "20-vlan50" = {
        netdevConfig = {
          Name = "vlan50";
          Kind = "vlan";
        };
        vlanConfig.Id = 50;
      };
    }
    // shimNetdevs;

    networks = {
      # Enslave the NIC to the bridge
      "10-enp0s31f6" = {
        matchConfig.Name = "enp0s31f6";
        networkConfig.Bridge = "br0";
      };

      # br0: DHCP, carries the VLANs (and its shim, via shimFor)
      "20-br0" = lib.recursiveUpdate {
        matchConfig.Name = "br0";
        networkConfig.DHCP = "ipv4";
        vlan = [
          "vlan15"
          "vlan40"
          "vlan50"
        ];
        linkConfig.RequiredForOnline = "routable";
      } (shimFor "br0");

      # VLAN interfaces: up, no host addresses (parents for Docker ipvlan)
      "30-vlan15" = lib.recursiveUpdate {
        matchConfig.Name = "vlan15";
        linkConfig.RequiredForOnline = "no";
      } (shimFor "vlan15");
      "30-vlan40" = lib.recursiveUpdate {
        matchConfig.Name = "vlan40";
        linkConfig.RequiredForOnline = "no";
      } (shimFor "vlan40");
      "30-vlan50" = lib.recursiveUpdate {
        matchConfig.Name = "vlan50";
        linkConfig.RequiredForOnline = "no";
      } (shimFor "vlan50");
    }
    // shimNetworks;
  };

  # networking.wireless.enable = true;  # Enables wireless support via wpa_supplicant.

  # Configure network proxy if necessary
  # networking.proxy.default = "http://user:password@proxy:port/";
  # networking.proxy.noProxy = "127.0.0.1,localhost,internal.domain";

  # Set your time zone.
  time.timeZone = "Europe/London";

  # Select internationalisation properties.
  i18n.defaultLocale = "en_GB.UTF-8";

  i18n.extraLocaleSettings = {
    LC_ADDRESS = "en_GB.UTF-8";
    LC_IDENTIFICATION = "en_GB.UTF-8";
    LC_MEASUREMENT = "en_GB.UTF-8";
    LC_MONETARY = "en_GB.UTF-8";
    LC_NAME = "en_GB.UTF-8";
    LC_NUMERIC = "en_GB.UTF-8";
    LC_PAPER = "en_GB.UTF-8";
    LC_TELEPHONE = "en_GB.UTF-8";
    LC_TIME = "en_GB.UTF-8";
  };

  # Configure console keymap
  console.keyMap = "uk";

  users.defaultUserShell = pkgs.zsh;

  # Define a user account. Don't forget to set a password with 'passwd'.
  users.users.chris = {
    isNormalUser = true;
    description = "Chris";
    extraGroups = [
      "docker"
      "wheel"
      "libvirtd"
    ];
    openssh.authorizedKeys.keys = [
      "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIKgZSwNSFRZk2XJBT6PXdeQdYJEUAYdhYZCtfcPwPtLt chris"
    ];
    packages = with pkgs; [ ];
  };

  # Allow unfree packages
  nixpkgs.config.allowUnfree = true;

  # List packages installed in system profile. To search, run:
  # $ nix search wget
  environment.systemPackages = with pkgs; [
    #  pkgs.k3s
    #  vim # Do not forget to add an editor to edit configuration.nix! The Nano editor is also installed by default.
    virt-manager
    msedit
    pciutils
    inxi
    killall
    perf
    fwts
    wget
    git
    tailscale
    smartmontools
    htop
    tmux
    zoxide
    borgbackup
    powertop
    rs-tftpd
    (pkgs.writeScriptBin "start-homelab" (builtins.readFile ./scripts/start-homelab.sh))
  ];

  # Some programs need SUID wrappers, can be configured further or are
  # started in user sessions.
  # programs.mtr.enable = true;
  # programs.gnupg.agent = {
  #   enable = true;
  #   enableSSHSupport = true;
  # };

  # List services that you want to enable:

  # Enable the OpenSSH daemon.
  services.openssh.enable = true;

  #services.k3s.enable = true;
  #services.k3s.role = "server";

  programs.zsh.enable = true;

  services.cockpit.enable = true;
  services.cockpit.plugins = [ pkgs.cockpit-machines ];
  services.cockpit.settings.WebService.Origins =
    lib.mkForce "https://192.168.10.9:9090 wss://192.168.10.9:9090";

  security.polkit.extraConfig = ''
    polkit.addRule(function(action, subject) {
      if ((action.id == "org.libvirt.unix.manage" ||
           action.id == "org.libvirt.unix.monitor") &&
          subject.user == "libvirtdbus") {
        return polkit.Result.YES;
      }
    });
  '';

  virtualisation.libvirtd.enable = true;
  virtualisation.libvirtd.dbus.enable = true;
  virtualisation.libvirtd.allowedBridges = [ "br0" ];
  virtualisation.libvirtd.onShutdown = "shutdown";
  virtualisation.libvirtd.onBoot = "ignore";
  # The libvirtd module puts cloud-hypervisor on virtchd's PATH unconditionally,
  # and cloud-hypervisor-53.1 is marked insecure (GHSA-v7p5-939x-236r). VMs here
  # run on QEMU, so drop it rather than permitting the insecure package.
  systemd.services.virtchd.path = lib.mkForce [ ];

  virtualisation.docker.enable = true;
  virtualisation.docker.enableOnBoot = false;
  virtualisation.docker.storageDriver = "zfs";
  virtualisation.docker.logDriver = "json-file";
  virtualisation.docker.daemon.settings = {
    data-root = "/vms/docker";
    default-address-pools = [
      {
        base = "172.17.0.0/12";
        size = 24;
      }
    ];
  };

  # Open ports in the firewall.
  networking.firewall.allowedTCPPorts = [ 6443 ];
  # networking.firewall.allowedUDPPorts = [ ... ];
  # Or disable the firewall altogether.
  networking.firewall.enable = false;

  # This value determines the NixOS release from which the default
  # settings for stateful data, like file locations and database versions
  # on your system were taken. It's perfectly fine and recommended to leave
  # this value at the release version of the first install of this system.
  # Before changing this value read the documentation for this option
  # (e.g. man configuration.nix or on https://nixos.org/nixos/options.html).
  system.stateVersion = "23.11"; # Did you read the comment?

}
