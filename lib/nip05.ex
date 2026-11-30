defmodule NostrEx.Nip05 do
  @moduledoc """
  Verify DNS identifiers from profiles according to [NIP-05](https://github.com/nostr-protocol/nips/blob/master/05.md).
  """

  @local_part_re ~r/^[a-z0-9._-]+$/
  @domain_re ~r/^[a-z0-9.-]+\.[a-z]{2,}$/

  @doc """
  Check a NIP-05 identifier's validity on the given domain.

  Accepts `"local@domain"` (or `"_@domain"` for root identifiers). Per NIP-05,
  the local-part is normalized to lowercase and HTTP redirects are disabled.
  """
  @spec verify(String.t(), keyword()) :: {:ok, {String.t(), String.t()}} | {:error, term()}
  def verify(addr, req_opts \\ []) when is_binary(addr) do
    with {:ok, name, domain} <- parse_identifier(addr),
         url = "https://#{domain}/.well-known/nostr.json?name=#{URI.encode_www_form(name)}",
         opts = Keyword.merge([redirect: false], req_opts),
         {:ok, %{status: 200, body: %{"names" => names}}} when is_map(names) <-
           Req.get(url, opts),
         {:ok, pubkey} when is_binary(pubkey) <- Map.fetch(names, name) do
      {:ok, {name, pubkey}}
    else
      :error ->
        {:error, "Name not found on domain for #{addr}"}

      {:ok, %{status: status}} when status != 200 ->
        {:error, "Unexpected HTTP status #{status}"}

      {:ok, %{status: 200}} ->
        {:error, "Invalid NIP-05 response body"}

      {:error, %Req.TransportError{reason: :nxdomain}} ->
        {:error, "Domain not found for #{addr}"}

      {:error, _reason} = err ->
        err
    end
  end

  defp parse_identifier(addr) do
    case String.split(addr, "@") do
      [raw_name, raw_domain] ->
        name = String.downcase(raw_name)
        domain = String.downcase(raw_domain)

        if Regex.match?(@local_part_re, name) and Regex.match?(@domain_re, domain) do
          {:ok, name, domain}
        else
          {:error, "Invalid NIP-05 identifier: #{addr}"}
        end

      _ ->
        {:error, "Invalid NIP-05 identifier: #{addr}"}
    end
  end
end
