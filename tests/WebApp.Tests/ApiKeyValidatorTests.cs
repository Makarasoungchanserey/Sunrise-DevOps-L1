using Microsoft.Extensions.Configuration;
using Microsoft.Extensions.Primitives;

namespace Sunrise.WebApp.Tests;

public class ApiKeyValidatorTests
{
    private static ApiKeyValidator CreateValidator(string? configuredKey) =>
        new(new ConfigurationBuilder()
            .AddInMemoryCollection(new Dictionary<string, string?> { ["App:ApiKey"] = configuredKey })
            .Build());

    [Theory]
    [InlineData("s3cret", "s3cret", true)]
    [InlineData("s3cret", "S3CRET", false)]
    [InlineData("s3cret", "s3cret-and-more", false)]
    [InlineData("s3cret", "", false)]
    [InlineData("", "", false)]
    [InlineData(null, "anything", false)]
    public void Compares_the_header_with_the_configured_key(string? configured, string provided, bool expected)
    {
        var validator = CreateValidator(configured);

        Assert.Equal(expected, validator.IsValid(new StringValues(provided)));
    }

    [Fact]
    public void Ignores_a_trailing_newline_in_the_secret_file()
    {
        var validator = CreateValidator("s3cret\n");

        Assert.True(validator.IsValid(new StringValues("s3cret")));
    }

    [Fact]
    public void Rejects_a_missing_header()
    {
        var validator = CreateValidator("s3cret");

        Assert.False(validator.IsValid(StringValues.Empty));
    }

    [Fact]
    public void Rejects_more_than_one_header_value()
    {
        var validator = CreateValidator("s3cret");

        Assert.False(validator.IsValid(new StringValues(["s3cret", "s3cret"])));
    }
}
