defmodule Badger.AddressTest do
  use ExUnit.Case, async: false

  alias Badger.MockClient

  # Valid 64-char hex string (x-only pubkey format).
  @test_pubkey String.duplicate("ab", 32)

  setup do
    MockClient.ensure_table()
    MockClient.clear_responses()
    :ok
  end

  describe "derive/2" do
    test "returns a valid address" do
      assert {:ok, address} = Badger.Address.derive(@test_pubkey, 0)
      assert is_binary(address)
      assert String.starts_with?(address, "bc1p_derived_")
    end

    test "sequential derivation indexes produce different addresses" do
      assert {:ok, addr_0} = Badger.Address.derive(@test_pubkey, 0)
      assert {:ok, addr_1} = Badger.Address.derive(@test_pubkey, 1)
      assert addr_0 != addr_1
    end

    test "returns error when getdescriptorinfo fails" do
      MockClient.set_response(:getdescriptorinfo, {:error, :rpc_unavailable})

      assert {:error, :rpc_unavailable} = Badger.Address.derive(@test_pubkey, 0)
    end

    test "returns error when deriveaddresses fails" do
      MockClient.set_response(:deriveaddresses, {:error, :invalid_descriptor})

      assert {:error, :invalid_descriptor} = Badger.Address.derive(@test_pubkey, 0)
    end

    test "rejects pubkey with invalid length" do
      assert {:error, :invalid_pubkey} = Badger.Address.derive("deadbeef", 0)
    end

    test "rejects pubkey with non-hex characters" do
      bad_key = String.duplicate("zz", 32)
      assert {:error, :invalid_pubkey} = Badger.Address.derive(bad_key, 0)
    end

    test "accepts 66-char compressed pubkey" do
      compressed = String.duplicate("ab", 33)
      assert {:ok, _address} = Badger.Address.derive(compressed, 0)
    end

    test "rejects empty string" do
      assert {:error, :invalid_pubkey} = Badger.Address.derive("", 0)
    end

    test "rejects negative index" do
      assert {:error, :invalid_params} = Badger.Address.derive(@test_pubkey, -1)
    end
  end
end
