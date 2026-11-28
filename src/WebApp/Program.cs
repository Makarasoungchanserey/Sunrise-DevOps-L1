using Sunrise.WebApp;

var builder = WebApplication.CreateBuilder(args);

// Docker Swarm mounts secrets as files in /run/secrets. Each file name becomes a
// configuration key: a secret mounted as "App__ApiKey" is read as "App:ApiKey".
// SECRETS_DIR lets you point at another folder when running locally.
builder.Configuration.AddKeyPerFile(builder.Configuration["SECRETS_DIR"] ?? "/run/secrets", optional: true);

builder.Services.AddHealthChecks();
builder.Services.AddSingleton(sp => AppInfo.From(
    sp.GetRequiredService<IConfiguration>(),
    sp.GetRequiredService<IHostEnvironment>()));
builder.Services.AddSingleton<ApiKeyValidator>();

var app = builder.Build();

app.Use(async (context, next) =>
{
    context.Response.Headers.XContentTypeOptions = "nosniff";
    context.Response.Headers.XFrameOptions = "DENY";
    context.Response.Headers["Referrer-Policy"] = "no-referrer";
    await next();
});

// Home page: shows the version and the container that answered, so a rolling update
// and the load balancing across replicas are visible during the demo.
app.MapGet("/", (AppInfo info) => Results.Content(HomePage.Render(info), "text/html; charset=utf-8"));

// Used by the Swarm health check and by the pipeline's smoke test.
app.MapHealthChecks("/healthz");

// The pipeline checks that the deployed image tag is the one answering.
app.MapGet("/version", (AppInfo info) => Results.Ok(new
{
    version = info.Version,
    host = info.Host,
    environment = info.Environment,
}));

// Protected by an API key that lives in a Swarm secret (staging and production).
app.MapGet("/api/admin/info", (HttpRequest request, ApiKeyValidator keys, AppInfo info) =>
    keys.IsValid(request.Headers["X-Api-Key"])
        ? Results.Ok(new
        {
            version = info.Version,
            host = info.Host,
            environment = info.Environment,
            startedAt = info.StartedAt,
            runtime = Environment.Version.ToString(),
        })
        : Results.Unauthorized());

app.Run();

// Lets the integration tests start the app with WebApplicationFactory<Program>.
public partial class Program
{
}
