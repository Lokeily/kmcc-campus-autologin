using System;
using System.Collections.Generic;
using System.Globalization;
using System.Diagnostics;
using System.Drawing;
using System.IO;
using System.Linq;
using System.Management;
using System.Net;
using System.Net.NetworkInformation;
using System.Net.Sockets;
using System.Runtime.InteropServices;
using System.Security.Cryptography;
using System.Text;
using System.Threading;
using System.Web.Script.Serialization;
using System.Windows.Forms;

// A bounded normal user-session process. The binary is invoked only by the
// explicit current-user Startup shortcut; it never executes auth or tasks.
static class StartupNotifier {
    [DllImport("shell32.dll")] static extern int SHQueryUserNotificationState(out int state);
    static readonly JavaScriptSerializer Json=new JavaScriptSerializer{MaxJsonLength=65536};
    static string StringValue(Dictionary<string,object> d,string key){object v;return d!=null&&d.TryGetValue(key,out v)?Convert.ToString(v,CultureInfo.InvariantCulture):"";}
    static Dictionary<string,object> ReadMap(string p){
        try{var f=new FileInfo(p);if(!f.Exists||f.Length>65536)return null;return Json.Deserialize<Dictionary<string,object>>(File.ReadAllText(p,Encoding.UTF8));}catch{return null;}
    }
    static Dictionary<string,object> ReadEvent(string p){
        object e;var d=ReadMap(p);return d!=null&&d.TryGetValue("StartupNotification",out e)?e as Dictionary<string,object>:null;
    }
    static string BootStamp(){
        try{using(var query=new ManagementObjectSearcher("SELECT LastBootUpTime FROM Win32_OperatingSystem"))
            using(var rows=query.Get())foreach(ManagementObject row in rows)using(row){
                return ManagementDateTimeConverter.ToDateTime(Convert.ToString(row["LastBootUpTime"])).ToUniversalTime().ToString("yyyyMMddHHmmss",CultureInfo.InvariantCulture);
            }}catch{}return "";
    }
    static bool ValidEvent(Dictionary<string,object> e,string boot,string lastBoot,DateTime now){
        if(e==null||String.IsNullOrEmpty(boot)||boot==lastBoot||StringValue(e,"Boot")!=boot)return false;
        string ev=StringValue(e,"Evidence");
        if(ev!="Accepted"&&ev!="ConfirmedOnline")return false;
        Guid id;if(!Guid.TryParse(StringValue(e,"Adapter"),out id))return false;
        string hash=StringValue(e,"Fingerprint");if(hash.Length!=64||hash.Any(c=>!Uri.IsHexDigit(c)))return false;
        DateTime bt,at;
        if(!DateTime.TryParseExact(boot,"yyyyMMddHHmmss",CultureInfo.InvariantCulture,DateTimeStyles.AssumeUniversal|DateTimeStyles.AdjustToUniversal,out bt))return false;
        if(!DateTime.TryParse(StringValue(e,"At"),CultureInfo.InvariantCulture,DateTimeStyles.RoundtripKind,out at))return false;
        double age=(now-at.ToUniversalTime()).TotalSeconds,up=(now-bt).TotalSeconds;
        return age>=0&&age<=120&&up>=0&&up<=420&&at.ToUniversalTime()>=bt;
    }
    static IPAddress SameCampusAdapter(Dictionary<string,object> e){
        string adapter=StringValue(e,"Adapter"),hash=StringValue(e,"Fingerprint");
        foreach(var n in NetworkInterface.GetAllNetworkInterfaces()){
            if(n.OperationalStatus!=OperationalStatus.Up||n.NetworkInterfaceType==NetworkInterfaceType.Loopback||!String.Equals(n.Id,adapter,StringComparison.OrdinalIgnoreCase))continue;
            var props=n.GetIPProperties();var ips=props.UnicastAddresses.Select(x=>x.Address).Where(x=>x.AddressFamily==AddressFamily.InterNetwork&&!x.ToString().StartsWith("169.254.",StringComparison.Ordinal)).ToArray();
            var gws=props.GatewayAddresses.Select(x=>x.Address).Where(x=>x.AddressFamily==AddressFamily.InterNetwork).Select(x=>x.ToString()).OrderBy(x=>x,StringComparer.Ordinal).ToArray();
            if(ips.Length==0||gws.Length==0)return null;
            string f=n.Id.ToUpperInvariant()+"|"+String.Join(",",ips.Select(x=>x.ToString()).OrderBy(x=>x,StringComparer.Ordinal).ToArray())+"|"+String.Join(",",gws);
            using(var sha=SHA256.Create()){
                string actual=BitConverter.ToString(sha.ComputeHash(Encoding.UTF8.GetBytes(f))).Replace("-","");
                if(actual!=hash)return null;
            }
            return ips[0];
        }
        return null;
    }
    // Read-only HTTPS check bound to the previously observed campus adapter, not
    // a random NIC or DNS/TCP probe. TLS certificate checks stay enabled.
    static bool InternetConfirmed(IPAddress source){
        if(source==null)return false;
        foreach(string url in new[]{"https://www.msftconnecttest.com/connecttest.txt","https://www.baidu.com/robots.txt"}){
            try{
                var request=(HttpWebRequest)WebRequest.Create(url);
                request.Proxy=null;request.AllowAutoRedirect=false;request.Timeout=3500;request.ReadWriteTimeout=3500;request.KeepAlive=false;
                request.ConnectionGroupName="KMCC-StartupNotice";
                request.ServicePoint.BindIPEndPointDelegate=delegate(ServicePoint p,IPEndPoint remote,int retry){if(retry>=2||remote.AddressFamily!=AddressFamily.InterNetwork)throw new SocketException((int)SocketError.AddressFamilyNotSupported);return new IPEndPoint(source,0);};
                try{
                    using(var resp=(HttpWebResponse)request.GetResponse()){
                        if(resp.StatusCode!=HttpStatusCode.OK||resp.ResponseUri.Scheme!="https")continue;
                        using(var stream=resp.GetResponseStream()){
                            var buf=new byte[4096];int off=0,k;while(off<buf.Length&&(k=stream.Read(buf,off,buf.Length-off))>0)off+=k;
                            string body=Encoding.UTF8.GetString(buf,0,off);
                            if(url.Contains("msftconnecttest")?body.Trim()=="Microsoft Connect Test":body.IndexOf("User-agent:",StringComparison.OrdinalIgnoreCase)>=0)return true;
                        }
                    }
                }finally{request.ServicePoint.CloseConnectionGroup(request.ConnectionGroupName);request.ServicePoint.BindIPEndPointDelegate=null;}
            }catch{}
        }
        return false;
    }
    static bool CanDeliver(bool enabled,bool valid,bool adapter,bool internet,bool osAccepts){return enabled&&valid&&adapter&&internet&&osAccepts;}
    static bool ClaimBoot(string p,string boot){
        string t=p+"."+Guid.NewGuid().ToString("N")+".tmp";
        try{
            // An exclusive ordinary-user file lock also deduplicates across interactive sessions.
            using(var gate=new FileStream(p+".lock",FileMode.OpenOrCreate,FileAccess.ReadWrite,FileShare.None)){
                if(StringValue(ReadMap(p),"Boot")==boot)return false;
                File.WriteAllText(t,Json.Serialize(new Dictionary<string,string>{{"Boot",boot}}),Encoding.UTF8);
                if(File.Exists(p))File.Replace(t,p,null);else File.Move(t,p);
                return true;
            }
        }catch{return false;}finally{try{if(File.Exists(t))File.Delete(t);}catch{}}
    }
    static bool ShellReady(){try{int state;return SHQueryUserNotificationState(out state)==0&&state==5;}catch{return false;}}
    static void Show(string root,string evidence){
        // Native shell balloon/toast. Windows notification settings and Focus Assist
        // remain authoritative; no topmost window, no focus activation, no override.
        using(var icon=new Icon(Path.Combine(root,"brand.ico")))
        using(var n=new NotifyIcon()){
            n.Icon=icon;n.Text="校园网助手";n.BalloonTipIcon=ToolTipIcon.Info;
            n.BalloonTipTitle=evidence=="Accepted"?"校园网已自动连接":"校园网连接已确认";
            n.BalloonTipText="网络已正常通畅";n.Visible=true;n.ShowBalloonTip(7000);
            var time=Stopwatch.StartNew();while(time.ElapsedMilliseconds<8500&&File.Exists(Path.Combine(root,"startup-notify.enabled"))){Application.DoEvents();Thread.Sleep(100);}n.Visible=false;
        }
    }
    static int SelfTest(){
        var now=new DateTime(2026,1,12,8,5,0,DateTimeKind.Utc);string boot=now.AddMinutes(-3).ToString("yyyyMMddHHmmss");
        var d=new Dictionary<string,object>{{"Boot",boot},{"At",now.AddSeconds(-3).ToString("o")},{"Evidence","Accepted"},{"Adapter",Guid.NewGuid().ToString("B").ToUpperInvariant()},{"Fingerprint",new string('A',64)}};
        if(!ValidEvent(d,boot,"",now)||ValidEvent(d,boot,boot,now)||ValidEvent(d,"wrong","",now)||ValidEvent(d,boot,"",now.AddMinutes(5)))return 1;
        d["Evidence"]="TCPOnly";if(ValidEvent(d,boot,"",now))return 2;d["Evidence"]="Accepted";
        if(!CanDeliver(true,true,true,true,true)||CanDeliver(true,true,true,false,true)||CanDeliver(true,true,false,true,true)||CanDeliver(false,true,true,true,true)||CanDeliver(true,true,true,true,false))return 3;
        string root=Path.Combine(Path.GetTempPath(),"kmcc-notify-fixture-"+Guid.NewGuid().ToString("N"));
        Directory.CreateDirectory(root);try{
            string p=Path.Combine(root,"claimed.json");if(!ClaimBoot(p,boot)||ClaimBoot(p,boot)||!ClaimBoot(p,"other-boot"))return 4;
        }finally{Directory.Delete(root,true);}
        return 0;
    }
    [STAThread]static int Main(string[] args){
        if(args.Length==1&&args[0]=="--self-test")return SelfTest();
        // Session zero and elevated service identities must not show desktop UI.
        if(Process.GetCurrentProcess().SessionId==0||!Environment.UserInteractive)return 0;
        string root=AppDomain.CurrentDomain.BaseDirectory,marker=Path.Combine(root,"startup-notify.enabled"),claim=Path.Combine(root,"startup-notified.json");
        if(!File.Exists(marker))return 0;string boot=BootStamp();if(String.IsNullOrEmpty(boot))return 0;
        bool owner=false;
        using(var mutex=new Mutex(true,"Local\\KMCC_StartupNotification",out owner)){
            if(!owner)return 0;
            try{
                var elapsed=Stopwatch.StartNew();int attempts=0;
                while(elapsed.Elapsed.TotalSeconds<180&&File.Exists(marker)){
                    string last=StringValue(ReadMap(claim),"Boot");if(last==boot)return 0;
                    var ev=ReadEvent(Path.Combine(root,"runtime-state.json"));
                    if(ValidEvent(ev,boot,last,DateTime.UtcNow)&&ShellReady()){
                        var source=SameCampusAdapter(ev);
                        if(source!=null&&attempts++<2){
                            bool internet=InternetConfirmed(source);
                            var current=ReadEvent(Path.Combine(root,"runtime-state.json"));
                            bool valid=ValidEvent(current,boot,last,DateTime.UtcNow)&&StringValue(current,"At")==StringValue(ev,"At");
                            bool same=SameCampusAdapter(ev)!=null;
                            if(CanDeliver(File.Exists(marker),valid,same,internet,ShellReady())&&ClaimBoot(claim,boot)){Show(root,StringValue(ev,"Evidence"));return 0;}
                            for(int i=0;i<40&&File.Exists(marker);i++)Thread.Sleep(250);
                        }else if(attempts>=2)return 0;
                    }
                    Thread.Sleep(2500);
                }
            }catch{}finally{mutex.ReleaseMutex();}
        }
        return 0;
    }
}
