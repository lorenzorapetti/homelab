{
  pkgs,
  config,
  ...
}: let
  # topf isn't in nixpkgs: install the pinned upstream release binary.
  # To bump: change `version`, then refresh `hash` with
  #   nix store prefetch-file https://github.com/postfinance/topf/releases/download/v<version>/topf_linux_amd64.tar.gz
  topf = pkgs.stdenvNoCC.mkDerivation rec {
    pname = "topf";
    version = "0.6.2";
    src = pkgs.fetchurl {
      url = "https://github.com/postfinance/topf/releases/download/v${version}/topf_linux_amd64.tar.gz";
      hash = "sha256-eT3IfJemVF/XPbgsNVgwZkTZ5pFAEPJjbRRwz1UnJAU=";
    };
    sourceRoot = ".";
    nativeBuildInputs = [pkgs.autoPatchelfHook];
    installPhase = ''
      runHook preInstall
      install -Dm755 topf $out/bin/topf
      runHook postInstall
    '';
  };

  # helm with the helm-diff plugin: `helmfile apply` diffs before upgrading, so
  # re-running `just bootstrap::helmfile` on an unchanged release is a no-op.
  helm = pkgs.wrapHelm pkgs.kubernetes-helm {
    plugins = [pkgs.kubernetes-helmPlugins.helm-diff];
  };
  helmfile = pkgs.helmfile.override {inherit (helm.passthru) pluginsDir;};
in {
  packages = with pkgs; [
    terraform
    sops
    gnupg
    age
    just
    talosctl
    topf
    kubectl
    yq-go
    helm
    helmfile
    cilium-cli
    fluxcd
    k9s
    kube-linter # lint Kubernetes manifests: `kube-linter lint kubernetes`
    renovate # renovate-config-validator, and `renovate --platform=local --dry-run=lookup`
  ];

  # .env (gitignored) holds local secrets, e.g. the Actual connection below.
  dotenv.enable = true;

  # Actual Budget CLI (not in nixpkgs), pinned to the server's version
  # (kubernetes/apps/actual/actual/app/deployment.yaml). Reads ACTUAL_SERVER_URL,
  # ACTUAL_SYNC_ID and ACTUAL_API_KEY from .env; the server accepts an API key
  # wherever it takes a session token. Usage: `actual accounts list`.
  scripts.actual = {
    description = "Actual Budget CLI (@actual-app/cli)";
    exec = let
      # renovate: datasource=npm depName=@actual-app/cli
      version = "26.12.0";
    in ''
      export ACTUAL_SESSION_TOKEN="''${ACTUAL_SESSION_TOKEN:-''${ACTUAL_API_KEY:-}}"
      export ACTUAL_DATA_DIR="''${ACTUAL_DATA_DIR:-${config.devenv.state}/actual-cli}"
      exec npx --yes @actual-app/cli@${version} "$@"
    '';
  };

  # Node for the Docusaurus site in docs/ (package.json engines: >=26).
  languages.javascript = {
    enable = true;
    package = pkgs.nodejs_26;
    npm.enable = true;
  };

  # Client configs written by `just talos::create` (both gitignored).
  env.TALOSCONFIG = "${config.devenv.root}/talos/talosconfig";
  env.KUBECONFIG = "${config.devenv.root}/kubeconfig";

  enterTest = ''
    terraform version
    sops --version
    gpg --version | head -1
    age --version
    just --version
    talosctl version --client --short
    topf --version
    kubectl version --client
    yq --version
    helm version --short
    helm diff version
    helmfile --version
    cilium version --client
    flux version --client
    kube-linter version
    node --version
    actual --version
  '';
}
