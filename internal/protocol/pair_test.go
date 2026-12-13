package protocol

import "testing"

func TestPairBundleAllowsEmptyRelayURL(t *testing.T) {
	id, err := GenerateIdentityKey()
	if err != nil {
		t.Fatal(err)
	}
	code, err := EncodePairBundle(PairBundle{
		RelayURL:   "",
		PairID:     "lan",
		PeerRole:   RoleMac,
		PeerPubB64: id.PublicBase64(),
	})
	if err != nil {
		t.Fatal(err)
	}
	got, err := DecodePairBundle(code)
	if err != nil {
		t.Fatal(err)
	}
	if got.RelayURL != "" || got.PairID != "lan" || got.PeerPubB64 != id.PublicBase64() {
		t.Fatalf("decoded = %+v", got)
	}
	_, err = EncodePairBundle(PairBundle{
		RelayURL:   "http://relay.example/ws",
		PairID:     "lan",
		PeerRole:   RoleMac,
		PeerPubB64: id.PublicBase64(),
	})
	if err == nil {
		t.Fatal("relay URL must be ws:// or wss:// when it is set")
	}
}
