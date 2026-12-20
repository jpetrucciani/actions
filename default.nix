{ pkgs ? let cfg = (builtins.fromJSON (builtins.readFile ./flake.lock)).nodes.cfg.locked;
  in import
    (fetchTarball {
      name = "source";
      url = "https://github.com/${cfg.owner}/${cfg.repo}/archive/${cfg.rev}.tar.gz";
      sha256 = cfg.narHash;
    })
    { }
}:
let
  formatter = pkgs.jfmt { projectRootFile = "flake.nix"; };
  lintPython = pkgs.python3.withPackages (p: [ p.pyyaml ]);
  scripts = {
    lint = pkgs.pog {
      name = "actions-lint";
      description = "Check source formatting, shell scripts, composite actions, security, and GitHub workflows";
      strict = true;
      runtimeInputs = [ formatter pkgs.actionlint pkgs.findutils pkgs.shellcheck pkgs.zizmor lintPython ];
      script = ''
        jfmt --ci --walk filesystem
        find . -maxdepth 4 -not -path './.git/*' -not -path './.direnv/*' -name '*.sh' -exec shellcheck {} +
        actionlint .github/workflows/*.yml
        zizmor --offline --min-severity=medium .github/workflows ./*/*/action.yml
        python3 scripts/lint-actions.py
      '';
    };
    test = pkgs.pog {
      name = "actions-test";
      description = "Run Nix, jix, tektite, and signed cache tests in temporary local stores";
      strict = true;
      runtimeInputs = with pkgs; [ _nix bash coreutils curl gnused jq openssl ];
      script = ''
        bash nix/setup/tests/config.sh
        bash jix/setup/tests/setup.sh
        bash tektite/setup/tests/setup.sh
        bash nix/publish-cache/benchmarks/local.sh 0
      '';
    };
  };
in
pkgs.mkShell {
  name = "actions";
  packages = (with pkgs; [ actionlint bash curl jq openssl shellcheck shfmt zizmor ]) ++ [ formatter lintPython ] ++ builtins.attrValues scripts;
  passthru = { inherit formatter scripts; };
}
