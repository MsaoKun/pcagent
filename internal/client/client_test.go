package client

import (
	"encoding/json"
	"io"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"strings"
	"testing"

	"pcagent/internal/auth"
	"pcagent/internal/proto"
)

func TestPinnedClientSignatureAndResponse(t *testing.T){
	const id="0123456789abcdef0123456789abcdef"
	priv,pub,err:=auth.NewKeyPair();if err!=nil{t.Fatal(err)}
	token:="synthetic-test-token"
	var responseID=id
	ts:=httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter,r *http.Request){
		if r.Header.Get(proto.ServerIDHeader)!=id{t.Error("missing pin")}
		b,err:=io.ReadAll(r.Body);if err!=nil{t.Error(err);return}
		canon:=auth.Canonical(r.Method,r.Host,r.URL.Path,b,r.Header.Get("X-Timestamp"),r.Header.Get("X-Nonce"),token,auth.CredentialID(pub),id)
		if !auth.Verify(pub,canon,r.Header.Get("X-Signature")){t.Error("signature does not bind destination")}
		if responseID!=""{w.Header().Set(proto.ServerIDHeader,responseID)}
		w.Write([]byte("{}"))
	}))
	defer ts.Close()
	cfg:=filepath.Join(t.TempDir(),"config.json")
	write:=func(c Config){
		t.Helper();b,err:=json.Marshal(c);if err!=nil{t.Fatal(err)};if err=os.WriteFile(cfg,b,0600);err!=nil{t.Fatal(err)}
	}
	for _,invalid:=range []string{"",id[:12],strings.ToUpper(id)}{
		write(Config{URL:ts.URL,ServerID:invalid})
		if _,err:=NewClient(cfg,&KeyToken{Key:priv,Token:token});err==nil{t.Fatal("invalid pin accepted")}
	}
	write(Config{URL:ts.URL,ServerID:id})
	c,err:=NewClient(cfg,&KeyToken{Key:priv,Token:token});if err!=nil{t.Fatal(err)}
	for _,method:=range []string{"POST","GET"}{
		var code int
		if method=="POST"{code,_,err=c.Post("/v1/status",[]byte("{}"))}else{code,_,err=c.Get("/v1/jobs")}
		if err!=nil || code!=200{t.Fatalf("correct pin: %d %v",code,err)}
	}
	for _,bad:=range []string{"",strings.Repeat("a",32)}{
		responseID=bad
		if _,_,err=c.Post("/v1/status",[]byte("{}"));err==nil || !strings.Contains(err.Error(),"server_id mismatch"){t.Fatal("mismatching response accepted",err)}
		if c.Cfg.ServerID!=id{t.Fatal("pin changed from response")}
	}
}
