defmodule NostrEx.Nip05Test do
  use ExUnit.Case, async: true

  alias NostrEx.Nip05

  defmodule FakeAdapter do
    def run(request) do
      fun = Process.get(:nip05_adapter_fun)
      fun.(request)
    end
  end

  defp with_adapter(fun) do
    Process.put(:nip05_adapter_fun, fun)
    [adapter: FakeAdapter]
  end

  describe "verify/2 input validation" do
    test "rejects malformed identifiers without raising" do
      assert {:error, _} = Nip05.verify("not-an-address")
      assert {:error, _} = Nip05.verify("a@b@c.com")
      assert {:error, _} = Nip05.verify("bob@localhost")
      assert {:error, _} = Nip05.verify("bob@evil.com/path#frag")
      assert {:error, _} = Nip05.verify("bad name@example.com")
    end

    test "normalizes local-part to lowercase and parses valid response" do
      opts =
        with_adapter(fn request ->
          assert request.url.host == "example.com"
          assert request.url.path == "/.well-known/nostr.json"
          assert request.url.query == "name=bob"
          assert request.options[:redirect] == false

          {request,
           Req.Response.new(
             status: 200,
             headers: [{"content-type", "application/json"}],
             body: ~s({"names":{"bob":"abcd1234"}})
           )}
        end)

      assert {:ok, {"bob", "abcd1234"}} = Nip05.verify("Bob@Example.COM", opts)
    end

    test "returns error on non-200 status, malformed body, or missing name" do
      missing =
        with_adapter(fn req ->
          {req,
           Req.Response.new(
             status: 200,
             headers: [{"content-type", "application/json"}],
             body: ~s({"names":{}})
           )}
        end)

      assert {:error, _} = Nip05.verify("bob@example.com", missing)

      bad_body =
        with_adapter(fn req ->
          {req,
           Req.Response.new(
             status: 200,
             headers: [{"content-type", "application/json"}],
             body: ~s({"unexpected":true})
           )}
        end)

      assert {:error, _} = Nip05.verify("bob@example.com", bad_body)

      not_found =
        with_adapter(fn req ->
          {req,
           Req.Response.new(
             status: 404,
             headers: [{"content-type", "text/plain"}],
             body: "nope"
           )}
        end)

      assert {:error, "Unexpected HTTP status 404"} = Nip05.verify("bob@example.com", not_found)
    end
  end
end
