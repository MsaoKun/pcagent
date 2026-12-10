package store

import (
	"os"
	"path/filepath"
	"sync"
	"testing"

	"pcagent/internal/proto"
)

func TestServerIDPersistence(t *testing.T) {
	dir:=t.TempDir()
	s,err:=Open(dir);if err!=nil{t.Fatal(err)}
	id,err:=s.ServerID();if err!=nil || !proto.ValidServerID(id){t.Fatal("first identity",err)}
	s2,err:=Open(dir);if err!=nil{t.Fatal(err)}
	again,err:=s2.ServerID();if err!=nil || again!=id{t.Fatal("identity changed",err)}
	other,err:=Open(t.TempDir());if err!=nil{t.Fatal(err)}
	b,err:=other.ServerID();if err!=nil || b==id{t.Fatal("independent identity",err)}
	path:=filepath.Join(dir,"server-id.txt")
	if err=os.WriteFile(path,[]byte("corrupt\n"),0600);err!=nil{t.Fatal(err)}
	if _,err=s2.ServerID();err==nil{t.Fatal("corrupt identity silently replaced")}
	raw,err:=os.ReadFile(path);if err!=nil || string(raw)!="corrupt\n"{t.Fatal("corrupt file overwritten",err)}
}
func TestServerIDConcurrentCreation(t *testing.T){
	dir:=t.TempDir()
	type result struct{id string;err error}
	ch:=make(chan result,12)
	var wg sync.WaitGroup
	for i:=0;i<12;i++{wg.Add(1);go func(){
		defer wg.Done()
		s,err:=Open(dir);if err!=nil{ch<-result{err:err};return}
		id,err:=s.ServerID();ch<-result{id,err}
	}()}
	wg.Wait();close(ch)
	var first string
	for r:=range ch{if r.err!=nil || !proto.ValidServerID(r.id){t.Fatal("concurrent creation",r.err)};if first==""{first=r.id};if r.id!=first{t.Fatal("identity overwritten")}}
}
