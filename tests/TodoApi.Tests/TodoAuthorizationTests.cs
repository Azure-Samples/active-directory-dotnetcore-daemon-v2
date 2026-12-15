using System.Net;
using System.Net.Http.Json;
using System.Security.Claims;
using System.Text.Encodings.Web;
using Microsoft.AspNetCore.Authentication;
using Microsoft.AspNetCore.Hosting;
using Microsoft.AspNetCore.TestHost;
using Microsoft.Extensions.Configuration;
using Microsoft.Extensions.DependencyInjection;
using Microsoft.Extensions.Logging;
using Microsoft.Extensions.Options;
using TodoList_WebApi;
using TodoList_WebApi.Models;
using Xunit;

namespace TodoApi.Tests;

public class TodoAuthorizationTests
{
    [Theory]
    [InlineData(null, HttpStatusCode.Unauthorized)]
    [InlineData("OtherAppRole", HttpStatusCode.Forbidden)]
    [InlineData("DaemonAppRole", HttpStatusCode.OK)]
    public async Task Get_enforces_application_role(string? role, HttpStatusCode expected)
    {
        using var server = new TestServer(new WebHostBuilder()
            .ConfigureAppConfiguration(builder => builder.AddInMemoryCollection(new Dictionary<string, string?>
            {
                ["AzureAd:Instance"] = "https://login.microsoftonline.com/",
                ["AzureAd:TenantId"] = "11111111-1111-1111-1111-111111111111",
                ["AzureAd:ClientId"] = "22222222-2222-2222-2222-222222222222",
            }))
            .UseStartup<Startup>()
            .ConfigureTestServices(services =>
            {
                services.AddControllers().AddApplicationPart(typeof(Startup).Assembly);
                services.AddAuthentication(options =>
                {
                    options.DefaultAuthenticateScheme = "Fixture";
                    options.DefaultChallengeScheme = "Fixture";
                    options.DefaultForbidScheme = "Fixture";
                }).AddScheme<AuthenticationSchemeOptions, FixtureIdentity>("Fixture", _ => { });
            }));

        using var client = server.CreateClient();
        if (role != null)
            client.DefaultRequestHeaders.Add("X-Fixture-Role", role);
        using var response = await client.GetAsync("https://localhost/api/todolist");
        Assert.Equal(expected, response.StatusCode);
        if (expected == HttpStatusCode.OK)
        {
            var todos = await response.Content.ReadFromJsonAsync<TodoItem[]>();
            Assert.Contains(todos!, todo => todo.Id == 1 && todo.Task == "Pick up groceries");
        }
    }

    private sealed class FixtureIdentity(IOptionsMonitor<AuthenticationSchemeOptions> options,
        ILoggerFactory logger, UrlEncoder encoder) : AuthenticationHandler<AuthenticationSchemeOptions>(options, logger, encoder)
    {
        protected override Task<AuthenticateResult> HandleAuthenticateAsync()
        {
            if (!Request.Headers.TryGetValue("X-Fixture-Role", out var role))
                return Task.FromResult(AuthenticateResult.NoResult());

            var identity = new ClaimsIdentity(new[] { new Claim(ClaimTypes.Role, role.ToString()) }, Scheme.Name);
            return Task.FromResult(AuthenticateResult.Success(
                new AuthenticationTicket(new ClaimsPrincipal(identity), Scheme.Name)));
        }
    }
}
