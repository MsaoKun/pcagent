package store

import (
	"crypto/rand"
	"encoding/hex"
	"errors"
	"fmt"
	"os"
	"path/filepath"

	"pcagent/internal/proto"
)

// ServerID is independent of keys, grants and credentials. Publish a fully
// written temporary file using a no-replace hard link, so simultaneous first
// starts cannot overwrite one another's identity. NTFS and common Linux
// local filesystems support hard links. Unsupported storage fails closed.
func (s *Store) ServerID() (string,error) {
	path:=filepath.Join(s.dir,"server-id.txt")
	read:=func()(string,error){
		info,err:=os.Lstat(path);if err!=nil{return "",err}
		if !info.Mode().IsRegular() || info.Size()!=33{return "",errors.New("invalid server-id.txt")}
		b,err:=os.ReadFile(path);if err!=nil{return "",err}
		if len(b)!=33 || b[32]!='\n' || !proto.ValidServerID(string(b[:32])){return "",errors.New("invalid server-id.txt")}
		return string(b[:32]),nil
	}
	id,err:=read()
	if err==nil || !os.IsNotExist(err){return id,err}
	var random [16]byte
	if _,err=rand.Read(random[:]);err!=nil{return "",err}
	id=hex.EncodeToString(random[:])
	f,err:=os.CreateTemp(s.dir,"server-id-*.tmp");if err!=nil{return "",err}
	defer os.Remove(f.Name())
	if _,err=f.WriteString(id+"\n");err!=nil{_ = f.Close();return "",err}
	if err=f.Sync();err!=nil{_ = f.Close();return "",err}
	if err=f.Close();err!=nil{return "",err}
	if err=os.Link(f.Name(),path);err!=nil {
		if os.IsExist(err){return read()}
		return "",fmt.Errorf("publish server-id.txt: %w",err)
	}
	return read()
}
