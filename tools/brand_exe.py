"""Set the unsigned IExpress build-time PE icon resources using Windows APIs.
The packaging tests verify the CAB and exact payload after this edit."""
import ctypes
from ctypes import wintypes as w
import struct
from pathlib import Path

def icon_entries(path):
    data=Path(path).read_bytes()
    reserved,typ,n=struct.unpack_from('<HHH',data)
    if (reserved,typ)!=(0,1) or not 1<=n<=20:
        raise ValueError('Invalid ICO header')
    entries=[]
    for i in range(n):
        item=struct.unpack_from('<BBBBHHII',data,6+i*16)
        length,offset=item[-2:]
        if offset<6+16*n or offset+length>len(data) or not length:
            raise ValueError('Invalid ICO entry bounds')
        entries.append((item[:-1],data[offset:offset+length],33000+i))
    return entries

def shape(ico):
    entries=icon_entries(ico)
    group=struct.pack('<HHH',0,1,len(entries))+b''.join(struct.pack('<BBBBHHIH',*fields,id_) for fields,_,id_ in entries)
    return group, entries

def api():
    k=ctypes.WinDLL('kernel32',use_last_error=True)
    def fn(n,restype,*args):
        f=getattr(k,n);f.restype=restype;f.argtypes=args;return f
    P=ctypes.c_void_p
    NC=ctypes.WINFUNCTYPE(w.BOOL,w.HMODULE,P,P,ctypes.c_ssize_t)
    LC=ctypes.WINFUNCTYPE(w.BOOL,w.HMODULE,P,P,w.WORD,ctypes.c_ssize_t)
    fn('LoadLibraryExW',w.HMODULE,w.LPCWSTR,w.HANDLE,w.DWORD)
    fn('FreeLibrary',w.BOOL,w.HMODULE)
    fn('EnumResourceNamesW',w.BOOL,w.HMODULE,P,NC,ctypes.c_ssize_t)
    fn('EnumResourceLanguagesW',w.BOOL,w.HMODULE,P,P,LC,ctypes.c_ssize_t)
    fn('FindResourceExW',P,w.HMODULE,P,P,w.WORD)
    fn('LoadResource',P,w.HMODULE,P)
    fn('LockResource',P,P)
    fn('SizeofResource',w.DWORD,w.HMODULE,P)
    fn('BeginUpdateResourceW',w.HANDLE,w.LPCWSTR,w.BOOL)
    fn('UpdateResourceW',w.BOOL,w.HANDLE,P,P,w.WORD,P,w.DWORD)
    fn('EndUpdateResourceW',w.BOOL,w.HANDLE,w.BOOL)
    return k,NC,LC

def resname(v):
    return int(v) if int(v)<=65535 else ctypes.wstring_at(v)
def ptr(n):
    return ctypes.c_void_p(n) if isinstance(n,int) else ctypes.cast(ctypes.c_wchar_p(n),ctypes.c_void_p)

def groups(k,NC,LC,mod):
    names=[]
    cb=NC(lambda m,t,n,p:names.append(resname(n)) or True)
    if not k.EnumResourceNamesW(mod,ptr(14),cb,0):
        raise ctypes.WinError(ctypes.get_last_error())
    out=[]
    for n in names:
        langs=[]
        lcb=LC(lambda m,t,n,l,p:langs.append(int(l)) or True)
        if not k.EnumResourceLanguagesW(mod,ptr(14),ptr(n),lcb,0):
            raise ctypes.WinError(ctypes.get_last_error())
        out.extend((n,l) for l in langs)
    if not out:raise RuntimeError('IExpress did not contain an icon group')
    return out

def read_resource(k,mod,t,n,lang):
    h=k.FindResourceExW(mod,ptr(t),ptr(n),lang)
    if not h:raise ctypes.WinError(ctypes.get_last_error())
    size=k.SizeofResource(mod,h)
    return ctypes.string_at(k.LockResource(k.LoadResource(mod,h)),size)

def set_icon(exe,ico):
    k,NC,LC=api()
    group,entries=shape(ico)
    mod=k.LoadLibraryExW(str(exe),None,2)
    if not mod:raise ctypes.WinError(ctypes.get_last_error())
    try:old=groups(k,NC,LC,mod)
    finally:k.FreeLibrary(mod)
    update=k.BeginUpdateResourceW(str(exe),False)
    if not update:raise ctypes.WinError(ctypes.get_last_error())
    committed=False
    def put(t,n,lang,data):
        buf=ctypes.create_string_buffer(data)
        if not k.UpdateResourceW(update,ptr(t),ptr(n),lang,ctypes.cast(buf,ctypes.c_void_p),len(data)):
            raise ctypes.WinError(ctypes.get_last_error())
    try:
        for lang in sorted({l for _,l in old}):
            for _,data,id_ in entries:put(3,id_,lang,data)
        for n,lang in old:put(14,n,lang,group)
        if not k.EndUpdateResourceW(update,False):raise ctypes.WinError(ctypes.get_last_error())
        committed=True
    finally:
        if not committed:k.EndUpdateResourceW(update,True)
    verify_icon(exe,ico)

def verify_icon(exe,ico):
    k,NC,LC=api()
    group,entries=shape(ico)
    mod=k.LoadLibraryExW(str(exe),None,2)
    if not mod:raise ctypes.WinError(ctypes.get_last_error())
    try:
        for n,lang in groups(k,NC,LC,mod):
            assert read_resource(k,mod,14,n,lang)==group,'EXE icon group mismatch'
            for _,data,id_ in entries:
                assert read_resource(k,mod,3,id_,lang)==data,'EXE icon image mismatch'
    finally:k.FreeLibrary(mod)
