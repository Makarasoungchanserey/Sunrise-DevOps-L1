using System.Security.Cryptography;
using System.Text;
using Microsoft.Extensions.Primitives;

namespace Sunrise.WebApp;

/// <summary>
/// Checks an X-Api-Key header against the configured App:ApiKey.
/// In staging and production the key comes from a Docker Swarm secret, never from
/// the image, the stack file or an environment variable.
/// </summary>
public sealed class ApiKeyValidator(IConfiguration configuration)
{
    public bool IsValid(StringValues provided)
    {
        var expected = configuration["App:ApiKey"]?.Trim();
        if (string.IsNullOrEmpty(expected) || provided.Count != 1 || string.IsNullOrEmpty(provided[0]))
        {
            return false;
        }

        return CryptographicOperations.FixedTimeEquals(
            Encoding.UTF8.GetBytes(expected),
            Encoding.UTF8.GetBytes(provided[0]!));
    }
}
