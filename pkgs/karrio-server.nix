{
  lib,
  stdenvNoCC,
  fetchurl,
  python3,
  makeWrapper,
  src,
  # A prebuilt interpreter env (python3.withPackages …) replaces the default
  # karrio-server-deps.nix set, letting a deployment share one env instance
  # across consumers (e.g. an n8n python runner) and add plugin packages
  # beside the server deps; bin/gunicorn must then come from that env.
  pythonEnv ? python3.withPackages (import ../karrio-server-deps.nix),
}:
let
  # karrio's documents module loads the bulma stylesheet from the CDN in a
  # module-level weasyprint.CSS(...) at Django URL-conf import time. Point that
  # call at a vendored copy so the server makes no CDN request (air-gapped hosts,
  # the hermetic VM test). Older srcs pass the URL literal and take a file://
  # URL; newer ones pass REMOTE_STYLESHEET_URL with asset_fetcher(), which
  # refuses file://, so the vendored file is read through `filename=` instead.
  bulmaCss = fetchurl {
    url = "https://cdn.jsdelivr.net/npm/bulma@0.9.3/css/bulma.min.css";
    sha256 = "1xkz2hyq84nxdp1zsxb5vjpw9w3d7xal2p6jk7bmfmd9g985nfsh";
  };
  generatorPath = "modules/documents/karrio/server/documents/generator.py";
  generatorSource = builtins.readFile "${src}/${generatorPath}";
  stylesheetCall =
    let
      constantCall = "weasyprint.CSS(url=REMOTE_STYLESHEET_URL, url_fetcher=asset_fetcher())";
      literalCall = ''weasyprint.CSS(url="https://cdn.jsdelivr.net/npm/bulma@0.9.3/css/bulma.min.css")'';
    in
    if lib.hasInfix constantCall generatorSource then
      {
        from = constantCall;
        to = ''weasyprint.CSS(filename="${bulmaCss}")'';
      }
    else if lib.hasInfix literalCall generatorSource then
      {
        from = literalCall;
        to = ''weasyprint.CSS(url="file://${bulmaCss}")'';
      }
    else
      throw "karrio-server: ${generatorPath} loads the bulma stylesheet in neither known form; update the vendored-stylesheet patch in pkgs/karrio-server.nix";
  # Source roots that extend the `karrio` pkgutil namespace, resolved from the
  # store copy of `src`. Mirrors ../dev-shell.nix but for a runtime package.
  # apps/api provides karrio.server.*; modules/* provide the rest.
  sourceRoots = [
    "apps/api"
    "modules/sdk"
    "modules/soap"
    "modules/cli"
    "modules/core"
    "modules/graph"
    "modules/data"
    "modules/events"
    "modules/manager"
    "modules/orders"
    "modules/proxy"
    "modules/pricing"
    "modules/documents"
    "modules/admin"
  ];
in
stdenvNoCC.mkDerivation {
  pname = "karrio-server";
  version = "unstable";
  inherit src;

  nativeBuildInputs = [ makeWrapper ];

  installPhase = ''
    runHook preInstall

    substituteInPlace ${generatorPath} \
      --replace-fail ${lib.escapeShellArg stylesheetCall.from} ${lib.escapeShellArg stylesheetCall.to}
    if grep -nE 'CSS\(url=(REMOTE_STYLESHEET_URL|"https?://)' ${generatorPath}; then
      echo "karrio-server: ${generatorPath} still loads a remote stylesheet" >&2
      exit 1
    fi

    mkdir -p $out/share/karrio
    cp -r . $out/share/karrio/src

    pythonpath=""
    for r in ${lib.concatStringsSep " " sourceRoots}; do
      pythonpath="$out/share/karrio/src/$r:$pythonpath"
    done
    # Connectors and plugins extend the namespace too.
    for d in $out/share/karrio/src/modules/connectors/*/ $out/share/karrio/src/plugins/*/; do
      [ -d "$d/karrio" ] && pythonpath="$d:$pythonpath"
    done

    # Strip the trailing separator left by the accumulator loops above; a
    # trailing colon makes Python treat CWD as an import path, which is unsafe
    # for a server process.
    pythonpath="''${pythonpath%:}"

    mkdir -p $out/bin
    makeWrapper ${pythonEnv}/bin/python3 $out/bin/karrio \
      --set PYTHONPATH "$pythonpath" \
      --set DJANGO_SETTINGS_MODULE karrio.server.settings \
      --add-flags "-m karrio.server"

    makeWrapper ${pythonEnv}/bin/gunicorn $out/bin/karrio-gunicorn \
      --set PYTHONPATH "$pythonpath" \
      --set DJANGO_SETTINGS_MODULE karrio.server.settings \
      --add-flags "--config $out/share/karrio/src/apps/api/gunicorn-cfg.py" \
      --add-flags "karrio.server.asgi" \
      --add-flags "-k karrio.server.workers.UvicornWorker"

    runHook postInstall
  '';

  meta = {
    description = "karrio Django server (API + management CLI) as a native Nix package";
    mainProgram = "karrio";
  };
}
