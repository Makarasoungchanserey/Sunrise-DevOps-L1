using System.Net;
using System.Net.Http.Json;
using Microsoft.AspNetCore.Mvc.Testing;

namespace Sunrise.WebApp.Tests;

public class EndpointTests(WebApplicationFactory<Program> factory) : IClassFixture<WebApplicationFactory<Program>>
{
    [Fact]
    public async Task Healthz_returns_200_Healthy()
    {
        var client = factory.CreateClient();

        var response = await client.GetAsync("/healthz");

        Assert.Equal(HttpStatusCode.OK, response.StatusCode);
        Assert.Equal("Healthy", await response.Content.ReadAsStringAsync());
    }

    [Fact]
    public async Task Version_reports_the_image_version()
    {
        var client = factory
            .WithWebHostBuilder(builder => builder.UseSetting("APP_VERSION", "v9.9"))
            .CreateClient();

        var body = await client.GetFromJsonAsync<VersionResponse>("/version");

        Assert.NotNull(body);
        Assert.Equal("v9.9", body.Version);
        Assert.False(string.IsNullOrEmpty(body.Host));
    }

    [Fact]
    public async Task Version_defaults_to_dev_when_not_set()
    {
        var client = factory.CreateClient();

        var body = await client.GetFromJsonAsync<VersionResponse>("/version");

        Assert.NotNull(body);
        Assert.Equal("dev", body.Version);
    }

    [Fact]
    public async Task Home_page_shows_the_app_and_sends_security_headers()
    {
        var client = factory.CreateClient();

        var response = await client.GetAsync("/");
        var html = await response.Content.ReadAsStringAsync();

        Assert.Equal(HttpStatusCode.OK, response.StatusCode);
        Assert.Contains("<h1>Sunrise</h1>", html);
        Assert.Equal("nosniff", response.Headers.GetValues("X-Content-Type-Options").Single());
        Assert.Equal("DENY", response.Headers.GetValues("X-Frame-Options").Single());
    }

    [Fact]
    public void Demo_a_failing_test_stops_the_pipeline()
    {
        // Fails on purpose for the live demo: Jenkins must stop at stage 3 and push nothing.
        Assert.Equal(4, 2 + 3);
    }

    [Fact]
    public async Task Admin_info_requires_the_api_key()
    {
        var client = factory
            .WithWebHostBuilder(builder => builder.UseSetting("App:ApiKey", "test-key"))
            .CreateClient();

        var withoutKey = await client.GetAsync("/api/admin/info");

        using var request = new HttpRequestMessage(HttpMethod.Get, "/api/admin/info");
        request.Headers.Add("X-Api-Key", "test-key");
        var withKey = await client.SendAsync(request);

        Assert.Equal(HttpStatusCode.Unauthorized, withoutKey.StatusCode);
        Assert.Equal(HttpStatusCode.OK, withKey.StatusCode);
    }

    private sealed record VersionResponse(string Version, string Host, string Environment);
}
