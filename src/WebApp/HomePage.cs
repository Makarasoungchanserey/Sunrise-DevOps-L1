using System.Net;

namespace Sunrise.WebApp;

/// <summary>A one-file HTML page; it refreshes every 3 seconds so a rollout is visible live.</summary>
public static class HomePage
{
    public static string Render(AppInfo info)
    {
        var version = WebUtility.HtmlEncode(info.Version);
        var host = WebUtility.HtmlEncode(info.Host);
        var environment = WebUtility.HtmlEncode(info.Environment);
        var started = info.StartedAt.ToString("yyyy-MM-dd HH:mm:ss");

        return $$"""
            <!doctype html>
            <html lang="en">
            <head>
              <meta charset="utf-8">
              <meta name="viewport" content="width=device-width, initial-scale=1">
              <meta http-equiv="refresh" content="3">
              <title>Sunrise {{version}}</title>
              <style>
                body { margin: 0; min-height: 100vh; display: grid; place-items: center;
                       font-family: system-ui, sans-serif; background: #0c0c0d; color: #f7f7f4; }
                main { text-align: center; }
                h1 { font-size: 3rem; margin: 0 0 .5rem; }
                .tagline { margin: 0 0 1rem; color: #c9d3e0; font-size: 1.1rem; }
                .version { font-size: 2rem; color: #8fb3f7; }
                dl { display: grid; grid-template-columns: auto auto; gap: .4rem 1rem;
                     justify-content: center; margin-top: 1.5rem; color: #c9d3e0; }
                dt { text-align: right; }
                dd { margin: 0; text-align: left; font-family: ui-monospace, monospace; }
              </style>
            </head>
            <body>
              <main>
                <h1>Sunrise</h1>
                <p class="tagline">Gated CI/CD &middot; GitHub &rarr; Jenkins &rarr; SonarQube &rarr; Trivy &rarr; Docker Swarm</p>
                <div class="version">{{version}}</div>
                <dl>
                  <dt>Container</dt><dd>{{host}}</dd>
                  <dt>Environment</dt><dd>{{environment}}</dd>
                  <dt>Started (UTC)</dt><dd>{{started}}</dd>
                </dl>
              </main>
            </body>
            </html>
            """;
    }
}
