{ pkgs, lib, ... }:
# Site change watcher: urlwatch on an hourly systemd timer, diffs pushed to ntfy.
#
# To watch another page, append an entry to `jobs` and deploy. Each entry is one urlwatch job
# (https://urlwatch.readthedocs.io/en/latest/jobs.html); the attrset is emitted as JSON, which
# urlwatch reads as YAML. A newly added job reports once as NEW, which doubles as a deploy check.
# Useful filters (applied in order, https://urlwatch.readthedocs.io/en/latest/filters.html):
#   { html2text = "re"; }                      whole page as text
#   { css = "main"; } / { xpath = "//h1"; }    narrow to an element first
#   { grep = "pattern"; } / { grepi = ... }    keep (drop) matching lines
#   { "re.sub" = { pattern = ...; repl = ...; }; }
#   { shellpipe = "${pkgs.jq}/bin/jq -r ..."; } JSON endpoints
# Pages that only render in a browser need `browser` jobs (playwright); not enabled here.
let
  # The service and timer only exist while this list is non-empty.
  jobs = [
    # SMBC Gold (NL) first-year-free campaign (ran 2025-02-03..04-30 and 2026-01-07..04-30).
    # smbc-card.com answers 403 to non-browser clients, but SMBC announces the campaign on
    # PR TIMES (2026-01-15), so watch a Google News search limited to press/news sites and keep
    # only matching titles. pubDate is kept so a re-run with the same title still diffs.
    # Remove once the 2027 campaign has been seen or by 2027-05.
    {
      name = "SMBC Gold (NL) first-year-free campaign";
      url = "https://news.google.com/rss/search?q=%E4%B8%89%E4%BA%95%E4%BD%8F%E5%8F%8B%E3%82%AB%E3%83%BC%E3%83%89%20%E3%82%B4%E3%83%BC%E3%83%AB%E3%83%89%20%E5%88%9D%E5%B9%B4%E5%BA%A6%E5%B9%B4%E4%BC%9A%E8%B2%BB%20%E7%84%A1%E6%96%99%20site%3Aprtimes.jp%20OR%20site%3Anews.mynavi.jp%20OR%20site%3Aimpress.co.jp%20OR%20site%3Aappbank.net&hl=ja&gl=JP&ceid=JP:ja";
      filter = [
        {
          # sort is last, so grep finding nothing still exits 0 and is not reported as an error.
          shellpipe = lib.concatStringsSep " | " [
            "${pkgs.gnused}/bin/sed 's/<item>/\\n/g'"
            "${pkgs.gnugrep}/bin/grep -E 'ゴールド.?[(（]NL[)）]'"
            "${pkgs.gnugrep}/bin/grep -E '初年度(の)?年会費(が)?無料'"
            "${pkgs.gnused}/bin/sed -E 's#^<title>([^<]*)</title>.*<pubDate>([^<]*)</pubDate>.*#\\2 | \\1#'"
            "${pkgs.coreutils}/bin/sort -u"
          ];
        }
      ];
    }
  ];

  # One YAML document per job; JSON is a YAML subset so toJSON needs no escaping rules of its own.
  urls = pkgs.writeText "site-watch-urls.yaml" (
    lib.concatMapStringsSep "\n---\n" builtins.toJSON jobs
  );

  # urlwatch 2.29 in nixpkgs predates the built-in ntfy reporter; the shell reporter pipes the
  # text report into this. NTFY_TOKEN/NTFY_TOPIC come from gatus.env like the other alerts.
  notify = pkgs.writeShellApplication {
    name = "site-watch-notify";
    bashOptions = [ ];
    text = ''
      body=$(${pkgs.coreutils}/bin/cat)
      [ -n "$body" ] || exit 0
      exec ${pkgs.curl}/bin/curl -fsS --max-time 15 \
        -H "Authorization: Bearer $NTFY_TOKEN" \
        -H "Title: site-watch" \
        -H "Tags: bell" \
        -H "Priority: high" \
        --data-binary "$body" \
        "http://127.0.0.1:8082/$NTFY_TOPIC" -o /dev/null
    '';
  };

  config = pkgs.writeText "site-watch-config.yaml" ''
    display: {new: true, error: true, unchanged: false, empty-diff: true}
    report:
      text: {details: true, footer: false, line_length: 75, minimal: false}
      stdout: {enabled: true, color: false}
      shell: {enabled: true, command: ['${lib.getExe notify}'], ignore_stdout: true, ignore_stderr: false}
    job_defaults: {all: {}, shell: {}, url: {}, browser: {}}
  '';
in
lib.mkIf (jobs != [ ]) {
  systemd.services.site-watch = {
    description = "urlwatch: watched pages → ntfy";
    after = [ "network-online.target" ];
    wants = [ "network-online.target" ];
    serviceConfig = {
      Type = "oneshot";
      DynamicUser = true;
      StateDirectory = "site-watch";
      EnvironmentFile = "/var/lib/secrets/gatus.env";
      # urlwatch silently drops shell jobs and shellpipe filters when the urls file lives in a
      # group/world-writable directory, which /nix/store (1775) is. Serve it from the state dir.
      ExecStartPre = "${pkgs.coreutils}/bin/install -m 0600 ${urls} /var/lib/site-watch/urls.yaml";
      ExecStart = "${pkgs.urlwatch}/bin/urlwatch --urls /var/lib/site-watch/urls.yaml --config ${config} --cache /var/lib/site-watch/cache.db";
      NoNewPrivileges = true;
      PrivateTmp = true;
      ProtectHome = true;
      ProtectSystem = "strict";
    };
  };

  systemd.timers.site-watch = {
    description = "Check watched pages hourly";
    wantedBy = [ "timers.target" ];
    timerConfig = {
      OnBootSec = "5min";
      OnUnitActiveSec = "1h";
      RandomizedDelaySec = "5min";
      Persistent = true;
    };
  };
}
