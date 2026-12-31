#Requires -Version 5.1
# Original native glass-inspired styling and short, event-driven transitions. No DWM blur, browser, or idle animation.
Add-Type -ReferencedAssemblies 'System','System.Drawing','System.Windows.Forms' -TypeDefinition @'
using System;
using System.Drawing;
using System.Drawing.Drawing2D;
using System.Windows.Forms;
using System.Runtime.InteropServices;

// WinForms AutoScroll can retain the old wide canvas extent after a resize and
// create a bogus horizontal scrollbar. This viewport owns exactly one native rail.
public static class CampusMotion {
    [DllImport("user32.dll",CharSet=CharSet.Unicode,SetLastError=true)]
    static extern bool SystemParametersInfoW(uint action,uint param,out int value,uint flags);
    public static bool SystemAllowsAnimation(){
        if(SystemInformation.HighContrast)return false;
        int value;
        try{return SystemParametersInfoW(0x1042,0,out value,0)&&value!=0;}catch{return false;}
    }
    public static float Ease(float t){return 1f-(float)Math.Pow(1f-Math.Max(0,Math.Min(1,t)),3);}
}
// Both animations are event-driven and use one-shot UI-thread timers. Never rasterize
// a password field or disable the real controls to animate. All positions settle exactly.
// An owned, non-activating native color veil makes the layout swap atomic from
// the user's perspective. It never captures, duplicates or rasterizes a field.
// Top-level layered opacity is supported without relying on undocumented child
// window theming; it is confined exactly to this form's content client rectangle.
sealed class CampusPageVeil : Form {
    public CampusPageVeil(){
        FormBorderStyle=FormBorderStyle.None;ShowInTaskbar=false;StartPosition=FormStartPosition.Manual;
        ControlBox=false;TabStop=false;Opacity=1;
    }
    protected override bool ShowWithoutActivation{get{return true;}}
    protected override CreateParams CreateParams{
        get{var p=base.CreateParams;p.ExStyle|=0x08000000|0x00000080|0x00000020;return p;}
    }
    protected override void WndProc(ref Message m){
        if(m.Msg==0x0084){m.Result=new IntPtr(-1);return;}base.WndProc(ref m);
    }
}
public sealed class CampusViewport : Panel {
    [DllImport("user32.dll")]static extern bool RedrawWindow(IntPtr window,IntPtr rect,IntPtr region,uint flags);
    [DllImport("dwmapi.dll")]static extern int DwmFlush();
    readonly VScrollBar rail=new VScrollBar();
    readonly Timer motion=new Timer();
    readonly System.Diagnostics.Stopwatch watch=new System.Diagnostics.Stopwatch();
    Panel sheet;CampusPageVeil veil;int contentHeight,alpha;double motionMs,lastTick;bool disposing,swapping;Control activeRoute;
    public bool NeedsScroll{get{return contentHeight>ClientSize.Height;}}
    public int ScrollOffset{get{return rail.Value;}}
    public int TransitionAlpha{get{return alpha;}}
    public bool TransitionActive{get{return motion.Enabled;}}
    public bool SwapCovered{get{return veil!=null&&!veil.IsDisposed&&veil.Visible;}}
    public int TransitionStarts{get;private set;}
    public CampusViewport(){
        SetStyle(ControlStyles.OptimizedDoubleBuffer|ControlStyles.AllPaintingInWmPaint|ControlStyles.ResizeRedraw,true);
        AutoScroll=false;rail.Dock=DockStyle.Right;rail.TabStop=true;rail.AccessibleName="页面垂直滚动";rail.Visible=false;
        Controls.Add(rail);rail.ValueChanged+=delegate{if(!swapping)FinishTransition();Place();};
        motion.Interval=15;motion.Tick+=delegate{
            if(disposing||IsDisposed){motion.Stop();return;}
            double now=watch.Elapsed.TotalMilliseconds;motionMs+=Math.Min(45,Math.Max(1,now-lastTick));lastTick=now;
            float t=(float)(motionMs/185.0);
            if(t>=1){FinishTransition();return;}
            alpha=(int)Math.Round(120*(1-CampusMotion.Ease(t)));
            if(veil!=null&&!veil.IsDisposed)veil.Opacity=Math.Max(.01,alpha/255.0);
        };
    }
    static void PaintNow(Control c){
        if(c!=null&&!c.IsDisposed&&c.IsHandleCreated)RedrawWindow(c.Handle,IntPtr.Zero,IntPtr.Zero,0x0001|0x0004|0x0080|0x0100);
    }
    static void FlushComposition(){try{DwmFlush();}catch{}}
    void Place(){if(sheet!=null&&!sheet.IsDisposed)sheet.Location=new Point(0,-rail.Value);}
    public void BeginSwap(bool enabled){
        FinishTransition();swapping=true;
        // Overlay the outgoing page with a light color wash, never an opaque empty screen.
        var owner=FindForm();
        if(enabled&&Visible&&owner!=null&&owner.Visible){
            try{
                if(veil==null||veil.IsDisposed)veil=new CampusPageVeil();
                veil.BackColor=BackColor;veil.Bounds=RectangleToScreen(ClientRectangle);veil.Opacity=120/255.0;
                if(!veil.Visible)veil.Show(owner);PaintNow(veil);
            }catch{if(veil!=null&&!veil.IsDisposed)veil.Hide();}
        }
    }
    public void ActivateRoute(Control next){
        if(next==null||next==activeRoute)return;
        // Each complete opaque, composited native page has its own parent HWND.
        // Incoming page covers outgoing BEFORE the outgoing page is hidden. Never
        // overlay two sets of child controls on a shared page or snapshot edits.
        var previous=activeRoute;
        next.BringToFront();next.Visible=true;activeRoute=next;
        PaintNow(next);
        if(previous!=null)previous.Visible=false;
    }
    public void CompleteLayout(bool enabled){
        try{if(sheet!=null)Place();PaintNow(this);FlushComposition();}
        finally{swapping=false;}
    }
    public void BeginTransition(bool enabled){
        if(!enabled||disposing||!Visible||!SwapCovered){FinishTransition();return;}
        TransitionStarts++;alpha=120;motionMs=0;lastTick=0;watch.Restart();motion.Start();
    }
    public void FinishTransition(){
        if(disposing||swapping)return;if(motion.Enabled)motion.Stop();watch.Stop();alpha=0;
        if(veil!=null&&!veil.IsDisposed&&veil.Visible){veil.Hide();PaintNow(this);}
    }
    public void Bind(Panel panel){sheet=panel;Controls.Add(panel);rail.BringToFront();}
    public void SetExtent(int w,int h,int step){
        if(sheet==null)return;
        if(!swapping)FinishTransition();int page=Math.Max(1,ClientSize.Height);
        contentHeight=Math.Max(1,h);int target=Math.Min(rail.Value,Math.Max(0,h-page));
        rail.Maximum=Math.Max(0,h-1);rail.LargeChange=page;rail.SmallChange=Math.Max(1,step);
        rail.Visible=NeedsScroll;rail.Value=target;sheet.SetBounds(0,-target,Math.Max(1,w),contentHeight);rail.BringToFront();
        if(swapping&&SwapCovered)veil.Bounds=RectangleToScreen(ClientRectangle);
    }
    public void ScrollToTop(){if(!swapping)FinishTransition();rail.Value=0;Place();}
    public void MoveBy(int amount){if(!swapping)FinishTransition();rail.Value=Math.Max(0,Math.Min(Math.Max(0,contentHeight-ClientSize.Height),rail.Value+amount));}
    public void RevealFocus(Control c){
        if(!NeedsScroll||c==null||!c.Visible||sheet==null)return;
        Point pt=PointToClient(c.PointToScreen(Point.Empty));
        if(pt.Y>=0&&pt.Y+c.Height<=ClientSize.Height)return;
        if(!swapping)FinishTransition();pt=PointToClient(c.PointToScreen(Point.Empty));
        if(pt.Y<0)MoveBy(pt.Y-4);else if(pt.Y+c.Height>ClientSize.Height)MoveBy(pt.Y+c.Height-ClientSize.Height+4);
    }
    protected override void OnMouseWheel(MouseEventArgs e){base.OnMouseWheel(e);if(NeedsScroll&&e.Delta!=0)MoveBy(-Math.Sign(e.Delta)*rail.SmallChange*3);}
    public void TrackKeyboard(Control c){
        foreach(Control x in c.Controls)TrackKeyboard(x);
        if(!(c is RichTextBox)&&!(c is ComboBox)&&!(c is TextBox))
            c.MouseWheel+=delegate(object o,MouseEventArgs e){
                if(!NeedsScroll||e.Delta==0)return;
                var he=e as HandledMouseEventArgs;if(he!=null&&!he.Handled){MoveBy(-Math.Sign(e.Delta)*rail.SmallChange*3);he.Handled=true;}
            };
        if(c.TabStop)c.Enter+=delegate{RevealFocus(c);};
    }
    protected override void Dispose(bool d){
        if(d&&!disposing){disposing=true;motion.Stop();motion.Dispose();watch.Stop();if(veil!=null&&!veil.IsDisposed)veil.Dispose();}
        base.Dispose(d);
    }
}
public sealed class CampusPageCanvas : Panel {
    public CampusPageCanvas(){SetStyle(ControlStyles.OptimizedDoubleBuffer|ControlStyles.AllPaintingInWmPaint|ControlStyles.ResizeRedraw,true);}
}
public sealed class CampusRoutePanel : Panel {
    public CampusRoutePanel(){SetStyle(ControlStyles.OptimizedDoubleBuffer|ControlStyles.AllPaintingInWmPaint|ControlStyles.ResizeRedraw,true);TabStop=false;}
    protected override CreateParams CreateParams{get{var p=base.CreateParams;p.ExStyle|=0x02000000;return p;}}
}

// Original system-utility identity: a bright navigation shell, frosted paper, and a sculpted
// signal core. Sharp raster text and native accessibility semantics are retained.
public static class CampusPaint {
    public static Color C(int v){return Color.FromArgb((v>>16)&255,(v>>8)&255,v&255);}
    public static Color Mix(Color a,Color b,float v){return Color.FromArgb((int)(a.R+(b.R-a.R)*v),(int)(a.G+(b.G-a.G)*v),(int)(a.B+(b.B-a.B)*v));}
    public static GraphicsPath Round(RectangleF r,float radius){
        float d=Math.Max(2,Math.Min(radius*2,Math.Min(r.Width,r.Height)));
        var p=new GraphicsPath();
        p.AddArc(r.Left,r.Top,d,d,180,90);p.AddArc(r.Right-d,r.Top,d,d,270,90);
        p.AddArc(r.Right-d,r.Bottom-d,d,d,0,90);p.AddArc(r.Left,r.Bottom-d,d,d,90,90);p.CloseFigure();return p;
    }
    public static void Glyph(Graphics g,string name,Color color,float x,float y,float size) {
        var save=g.Save();g.TranslateTransform(x,y);g.ScaleTransform(size/24f,size/24f);
        using(var p=new Pen(color,1.65f)){
            p.StartCap=p.EndCap=LineCap.Round;p.LineJoin=LineJoin.Round;
            switch(name){
                case "Overview":
                    using(var path=new GraphicsPath()){
                        path.AddLines(new PointF[]{new PointF(4,10),new PointF(12,3),new PointF(20,10),new PointF(20,21),new PointF(15,21),new PointF(15,15),new PointF(9,15),new PointF(9,21),new PointF(4,21),new PointF(4,10)});g.DrawPath(p,path);
                    }break;
                case "Setup":
                    g.DrawLine(p,4,6,20,6);g.DrawLine(p,4,12,20,12);g.DrawLine(p,4,18,20,18);
                    foreach(var q in new PointF[]{new PointF(8,6),new PointF(16,12),new PointF(10,18)}){
                        using(var brush=new SolidBrush(color))g.FillEllipse(brush,q.X-2.35f,q.Y-2.35f,4.7f,4.7f);
                    }break;
                case "Tools":
                    g.DrawRectangle(p,3,4,18,16);g.DrawLines(p,new PointF[]{new PointF(6,13),new PointF(9,13),new PointF(11,9),new PointF(14,16),new PointF(16,12),new PointF(18,12)});break;
                case "Account":
                    g.DrawEllipse(p,8,3,8,8);g.DrawArc(p,4,12,16,11,180,180);break;
                case "External":
                    g.DrawLine(p,13,3,21,3);g.DrawLine(p,21,3,21,11);g.DrawLine(p,21,3,10,14);g.DrawLines(p,new PointF[]{new PointF(10,5),new PointF(4,5),new PointF(4,20),new PointF(19,20),new PointF(19,14)});break;
                case "Copy":
                    g.DrawRectangle(p,8,8,12,13);g.DrawLines(p,new PointF[]{new PointF(16,5),new PointF(4,5),new PointF(4,17),new PointF(6,17)});break;
                case "Refresh":
                    g.DrawArc(p,4,4,16,16,45,295);g.DrawLines(p,new PointF[]{new PointF(19,4),new PointF(19,10),new PointF(13,10)});break;
                case "Arrow":
                    g.DrawLine(p,4,12,19,12);g.DrawLines(p,new PointF[]{new PointF(13,6),new PointF(19,12),new PointF(13,18)});break;
                case "Wifi":
                    g.DrawArc(p,-1,3,26,25,224,92);g.DrawArc(p,4,8,16,16,223,94);g.DrawArc(p,8,12,8,8,222,96);
                    using(var b=new SolidBrush(color))g.FillEllipse(b,10.6f,17,2.8f,2.8f);break;
                case "Lock":
                    g.DrawArc(p,7,3,10,11,180,180);g.DrawRectangle(p,5,10,14,11);g.DrawLine(p,12,14,12,17);break;
                case "Moon":
                    g.DrawArc(p,4,3,17,17,36,292);g.DrawArc(p,10,1,14,14,95,140);break;
                case "Dot":
                    using(var b=new SolidBrush(color))g.FillEllipse(b,8,8,8,8);break;
            }
        }g.Restore(save);
    }
}
// A single moving rounded selection capsule, drawn behind native buttons. Its image
// is never captured from controls. Child paint uses the exact same surface geometry.
public sealed class CampusNavSurface : Panel {
    readonly Timer motion=new Timer();
    readonly System.Diagnostics.Stopwatch watch=new System.Diagnostics.Stopwatch();
    RectangleF current,from,target;double motionMs,lastTick;
    bool disposing,hasTarget;
    public Color PillTop=Color.White,PillBottom=Color.White,PillBorder=Color.LightGray,TrackColor=Color.White;
    public bool Compact=false,Contrast=false;
    public bool TransitionActive{get{return motion.Enabled;}}
    public RectangleF IndicatorBounds{get{return current;}}
    public int TransitionStarts{get;private set;}
    public CampusNavSurface(){
        SetStyle(ControlStyles.UserPaint|ControlStyles.AllPaintingInWmPaint|ControlStyles.OptimizedDoubleBuffer|ControlStyles.ResizeRedraw,true);
        motion.Interval=15;motion.Tick+=delegate{
            if(disposing||IsDisposed){motion.Stop();return;}
            double now=watch.Elapsed.TotalMilliseconds;motionMs+=Math.Min(45,Math.Max(1,now-lastTick));lastTick=now;float t=(float)(motionMs/230.0);
            if(t>=1){FinishTransition();return;}
            float k=CampusMotion.Ease(t);
            current=new RectangleF(from.X+(target.X-from.X)*k,from.Y+(target.Y-from.Y)*k,from.Width+(target.Width-from.Width)*k,from.Height+(target.Height-from.Height)*k);
            InvalidateSurface();
        };
    }
    public void SetSelection(Control b,bool animate){
        if(b==null||b.IsDisposed||disposing)return;
        var rect=b.Bounds;rect.Inflate(-1,-1);var next=(RectangleF)rect;
        if(hasTarget&&target.Equals(next)&&motion.Enabled&&animate)return;
        motion.Stop();watch.Stop();
        if(!hasTarget||!animate||!Visible||Contrast||current.Equals(next)){
            target=next;current=next;hasTarget=true;InvalidateSurface();return;
        }
        from=current;target=next;TransitionStarts++;motionMs=0;lastTick=0;watch.Restart();motion.Start();InvalidateSurface();
    }
    public void FinishTransition(){
        if(disposing)return;if(motion.Enabled)motion.Stop();watch.Stop();if(hasTarget){current=target;InvalidateSurface();}
    }
    public void InvalidateSurface(){Invalidate();foreach(Control c in Controls)c.Invalidate();}
    void PaintShared(Graphics g){
        g.SmoothingMode=SmoothingMode.AntiAlias;
        if(Contrast||Width<4||Height<4)return;
        if(Compact){
            using(var path=CampusPaint.Round(new RectangleF(0,0,Width-1,Height-1),Height/2f))
            using(var brush=new SolidBrush(TrackColor))g.FillPath(brush,path);
        }
        if(!hasTarget||current.Width<3||current.Height<3)return;
        var r=current;
        using(var path=CampusPaint.Round(r,r.Height/2f)){
            using(var glass=new LinearGradientBrush(r,PillTop,PillBottom,90f))g.FillPath(glass,path);
            using(var pen=new Pen(PillBorder,1f))g.DrawPath(pen,path);
        }
    }
    protected override void OnPaintBackground(PaintEventArgs e){e.Graphics.Clear(BackColor);PaintShared(e.Graphics);}
    public void PaintButtonSurface(Graphics g,Control child){
        g.Clear(BackColor);var save=g.Save();g.TranslateTransform(-child.Left,-child.Top);PaintShared(g);g.Restore(save);
    }
    protected override void Dispose(bool d){if(d&&!disposing){disposing=true;motion.Stop();motion.Dispose();watch.Stop();}base.Dispose(d);}
}
public sealed class CampusFieldShell : Panel {
    public Color Edge=Color.LightGray, FocusEdge=Color.RoyalBlue;
    public bool Contrast;
    public CampusFieldShell(){SetStyle(ControlStyles.UserPaint|ControlStyles.AllPaintingInWmPaint|ControlStyles.OptimizedDoubleBuffer|ControlStyles.ResizeRedraw,true);}
    protected override void OnEnter(EventArgs e){base.OnEnter(e);Invalidate();}
    protected override void OnLeave(EventArgs e){base.OnLeave(e);Invalidate();}
    protected override void OnPaintBackground(PaintEventArgs e){
        var g=e.Graphics;g.Clear(Parent!=null?Parent.BackColor:BackColor);
        if(Width<4||Height<4)return;
        g.SmoothingMode=SmoothingMode.AntiAlias;
        using(var path=CampusPaint.Round(new RectangleF(1,1,Width-3,Height-3),Contrast?3:Math.Min(12,Height/3f))){
            using(var b=new SolidBrush(BackColor))g.FillPath(b,path);
            using(var p=new Pen(ContainsFocus?FocusEdge:Edge,ContainsFocus?1.6f:1f))g.DrawPath(p,path);
        }
    }
}
public static class CampusTextHint {
    [DllImport("user32.dll",CharSet=CharSet.Unicode)]
    static extern IntPtr SendMessageW(IntPtr hwnd,uint msg,IntPtr wParam,string text);
    public static void Apply(TextBox box,string text){try{SendMessageW(box.Handle,0x1501,IntPtr.Zero,text);}catch{}}
}
public sealed class CampusActionButton : Button {
    public string Glyph = "";
    public bool Leading = false;
    public bool Stacked = false;
    public bool Contrast = false;
    public bool Selected = false;
    public Color DisabledInk = Color.Gray;
    bool hover=false,pressed=false;
    const TextFormatFlags BasicText=TextFormatFlags.VerticalCenter|TextFormatFlags.SingleLine|TextFormatFlags.EndEllipsis|TextFormatFlags.NoPadding|TextFormatFlags.NoPrefix;
    int TextWidth(){return TextRenderer.MeasureText(Text,Font,new Size(10000,1000),TextFormatFlags.SingleLine|TextFormatFlags.NoPadding|TextFormatFlags.NoPrefix).Width;}
    Rectangle TextRect(out int icon,out int x){
        float scale=Math.Max(1,Font.SizeInPoints/11f);
        icon=(int)(18*scale);x=0;
        var tr=new Rectangle(6,0,Math.Max(1,Width-12),Height);
        if(Stacked&&!String.IsNullOrEmpty(Glyph)){
            icon=Math.Max(14,(int)(19*scale));x=(Width-icon)/2;
            return new Rectangle(2,icon+9,Math.Max(1,Width-4),Math.Max(1,Height-icon-12));
        }
        if(!String.IsNullOrEmpty(Glyph)){
            x=Leading?15:(Width-TextWidth()-icon-7)/2;
            x=Math.Max(7,x);
            tr=new Rectangle(x+icon+7,0,Math.Max(1,Width-x-icon-11),Height);
        }
        return tr;
    }
    public bool TextFits {get {int icon,x;return TextWidth()<=TextRect(out icon,out x).Width;}}
    public CampusActionButton(){
        SetStyle(ControlStyles.UserPaint|ControlStyles.AllPaintingInWmPaint|ControlStyles.OptimizedDoubleBuffer|ControlStyles.ResizeRedraw,true);
    }
    protected override void OnMouseEnter(EventArgs e){base.OnMouseEnter(e);hover=true;Invalidate();}
    protected override void OnMouseLeave(EventArgs e){base.OnMouseLeave(e);hover=false;pressed=false;Invalidate();}
    protected override void OnMouseDown(MouseEventArgs e){base.OnMouseDown(e);if(e.Button==MouseButtons.Left)pressed=true;Invalidate();}
    protected override void OnMouseUp(MouseEventArgs e){base.OnMouseUp(e);pressed=false;Invalidate();}
    protected override void OnGotFocus(EventArgs e){base.OnGotFocus(e);Invalidate();}
    protected override void OnLostFocus(EventArgs e){base.OnLostFocus(e);pressed=false;Invalidate();}
    protected override void OnEnabledChanged(EventArgs e){base.OnEnabledChanged(e);Invalidate();}
    protected override void OnPaint(PaintEventArgs e){
        if(Contrast&&!(Parent is CampusNavSurface)){base.OnPaint(e);return;}
        var g=e.Graphics;var r=ClientRectangle;
        if(Contrast){
            g.Clear(SystemColors.Control);g.SmoothingMode=SmoothingMode.AntiAlias;
            Color contrastInk=Selected?SystemColors.HighlightText:SystemColors.ControlText;
            if(Selected){
                using(var path=CampusPaint.Round(new RectangleF(1,1,Math.Max(2,Width-3),Math.Max(2,Height-3)),18))
                using(var brush=new SolidBrush(SystemColors.Highlight))g.FillPath(brush,path);
            }
            if(Focused&&ShowFocusCues)ControlPaint.DrawFocusRectangle(g,new Rectangle(2,2,Math.Max(2,Width-4),Math.Max(2,Height-4)),contrastInk,SystemColors.Control);
            int gi,gx;var txt=TextRect(out gi,out gx);
            if(!String.IsNullOrEmpty(Glyph))CampusPaint.Glyph(g,Glyph,contrastInk,gx,Stacked?7:(r.Height-gi)/2f,gi);
            TextRenderer.DrawText(g,Text,Font,txt,contrastInk,BasicText|(Stacked||(!Leading&&String.IsNullOrEmpty(Glyph))?TextFormatFlags.HorizontalCenter:TextFormatFlags.Left));
            return;
        }
        if(r.Width<5 || r.Height<5)return;
        Color under=Parent!=null?Parent.BackColor:BackColor;
        var nav=Parent as CampusNavSurface;
        if(nav!=null)nav.PaintButtonSurface(g,this);else g.Clear(under);
        g.SmoothingMode=SmoothingMode.AntiAlias;
        Color surface=BackColor;
        if(!Enabled)surface=CampusPaint.Mix(surface,under,.40f);
        else if(pressed)surface=CampusPaint.Mix(surface,Color.Black,.09f);
        else if(hover)surface=CampusPaint.Mix(surface,ForeColor,.06f);
        float scale=Math.Max(1,Font.SizeInPoints/11f);
        var box=new RectangleF(1,1,r.Width-2,r.Height-2);
        using(var path=CampusPaint.Round(box,nav!=null?r.Height/2f:Math.Min(r.Height*.25f,10f*scale))){
            if(nav==null){using(var b=new SolidBrush(surface))g.FillPath(b,path);}
            else if(Enabled&&(hover||pressed)){using(var b=new SolidBrush(Color.FromArgb(pressed?24:12,ForeColor)))g.FillPath(b,path);}
            if(nav==null&&Selected){using(var p=new Pen(CampusPaint.Mix(surface,ForeColor,.18f),1))g.DrawPath(p,path);}
            if(Focused&&ShowFocusCues){using(var p=new Pen(ForeColor,1.7f))g.DrawPath(p,path);}
        }
        Color ink=Enabled?ForeColor:DisabledInk;int icon,x;
        var tr=TextRect(out icon,out x);
        if(!String.IsNullOrEmpty(Glyph))CampusPaint.Glyph(g,Glyph,ink,x,Stacked?7:(r.Height-icon)/2f,icon);
        TextRenderer.DrawText(g,Text,Font,tr,ink,BasicText|(Stacked?TextFormatFlags.HorizontalCenter:(Leading||!String.IsNullOrEmpty(Glyph)?TextFormatFlags.Left:TextFormatFlags.HorizontalCenter)));
    }
}
public sealed class CampusSignalSurface : Panel {
    [DllImport("user32.dll")]
    public static extern IntPtr GetForegroundWindow();
    public string Tone="Light",Material="paper",Status="Setup";
    public bool Compact=false;
    public static Image Brand;
    public CampusSignalSurface() {
        SetStyle(ControlStyles.UserPaint|ControlStyles.AllPaintingInWmPaint|ControlStyles.OptimizedDoubleBuffer|ControlStyles.ResizeRedraw,true);
    }
    static Color C(int v){return CampusPaint.C(v);}
    protected override void OnPaintBackground(PaintEventArgs e){
        var g=e.Graphics;var b=ClientRectangle;if(b.Width<2||b.Height<2)return;
        g.SmoothingMode=SmoothingMode.AntiAlias;
        if(Tone=="Contrast"){
            g.Clear(SystemColors.Window);
            if(Material=="brand")CampusPaint.Glyph(g,"Wifi",SystemColors.WindowText,b.Width*.12f,b.Height*.12f,b.Width*.76f);
            return;
        }
        bool d=Tone=="Dark";Color under=Parent!=null?Parent.BackColor:BackColor;g.Clear(under);
        if(Material=="sidebar"){
            using(var wash=new LinearGradientBrush(b,d?C(0x181f31):C(0xf0f4fb),d?C(0x151a27):C(0xeaf0f9),90f))g.FillRectangle(wash,b);
            using(var p=new Pen(d?C(0x303a4c):C(0xd6deeb)))g.DrawLine(p,b.Right-1,0,b.Right-1,b.Height);return;
        }
        using(var outer=CampusPaint.Round(new RectangleF(1,1,b.Width-3,b.Height-3),Math.Min(20f,b.Height/4f))){
            Color edge=d?C(0x384257):C(0xd5deee);
            if(Material=="paper"){
                using(var wash=new SolidBrush(BackColor))g.FillPath(wash,outer);
                using(var p=new Pen(edge))g.DrawPath(p,outer);return;
            }
            var saved=g.Save();g.SetClip(outer);
            if(Material=="brand"){
                if(Brand!=null){
                    g.Restore(saved);g.InterpolationMode=InterpolationMode.HighQualityBicubic;
                    g.DrawImage(Brand,new RectangleF(0,0,b.Width,b.Height));return;
                }
                using(var wash=new LinearGradientBrush(b,d?C(0x95b6ff):C(0x4278f5),d?C(0x5487f1):C(0x1d4ab7),38f))g.FillRectangle(wash,b);
                CampusPaint.Glyph(g,"Wifi",Color.White,b.Width*.16f,b.Height*.16f,b.Width*.68f);
                g.Restore(saved);return;
            }
            Color start=d?C(0x1b2540):C(0xe9efff),end=d?C(0x263b62):C(0xcbdcff);
            using(var wash=new LinearGradientBrush(b,start,end,28f))g.FillRectangle(wash,b);
            // Small, luminous core moves compositionally to fit compact layouts. Three layers
            // are decorative material, not a fabricated connection/ping chart.
            if(!Compact){
                float size=Math.Min(b.Width*.35f,b.Height*.89f);
                float cx=b.Width-size*.73f,cy=b.Height*.50f;
                float ang=Status=="Paused"?20f:Status=="Alive"?-22f:-7f;
                var tr=g.Save();
                g.TranslateTransform(cx,cy);g.RotateTransform(ang);g.ScaleTransform(size/220f,size/220f);
                var orb=new RectangleF(-95,-95,190,190);
                using(var op=new GraphicsPath()){
                    op.AddEllipse(orb);using(var radial=new PathGradientBrush(op)){
                        radial.CenterColor=Color.FromArgb(d?85:220,Color.White);
                        radial.SurroundColors=new Color[]{Color.FromArgb(0,d?C(0x8bacff):C(0x537cf2))};
                        radial.CenterPoint=new PointF(-45,-48);g.FillPath(radial,op);
                    }
                }
                for(int k=0;k<3;k++){
                    float inset=k*12;var ring=new RectangleF(-99+inset,-81+inset,198-2*inset,162-2*inset);
                    using(var p=new Pen(Color.FromArgb(d?32:44,d?C(0xc6d8ff):C(0x416ed6)),2.1f))g.DrawEllipse(p,ring);
                    using(var p=new Pen(Color.FromArgb(125-k*22,Color.White),2.5f)){p.StartCap=p.EndCap=LineCap.Round;g.DrawArc(p,ring,195,108);}
                }
                var core=new RectangleF(-73,-73,146,146);
                if(Brand!=null){
                    g.InterpolationMode=InterpolationMode.HighQualityBicubic;
                    g.DrawImage(Brand,core);
                }else{
                    using(var pth=CampusPaint.Round(core,35))
                    using(var br=new LinearGradientBrush(core,d?C(0x8babf7):Color.White,d?C(0x3e60a2):C(0xa4bbf8),42f)){
                        g.FillPath(br,pth);
                        using(var p=new Pen(Color.FromArgb(150,Color.White),1.5f))g.DrawPath(p,pth);
                    }
                    CampusPaint.Glyph(g,"Wifi",d?C(0xffffff):C(0x2858bc),-40,-40,80);
                }
                g.Restore(tr);
            }
            g.Restore(saved);
            using(var p=new Pen(Color.FromArgb(d?55:180,Color.White)))g.DrawPath(p,outer);
        }
    }
}
public sealed class CampusTimedWebClient : System.Net.WebClient {
    protected override System.Net.WebRequest GetWebRequest(Uri address){
        var r=base.GetWebRequest(address);r.Timeout=4000;var h=r as System.Net.HttpWebRequest;
        if(h!=null)h.ReadWriteTimeout=4000;return r;
    }
}
'@ -ErrorAction Stop

function As-Color([string]$hex){return [System.Drawing.ColorTranslator]::FromHtml($hex)}
function Get-AirPalette([string]$theme) {
    if($theme -eq 'Contrast'){
        return @{Bg=[System.Drawing.SystemColors]::Window;Card=[System.Drawing.SystemColors]::Window;Text=[System.Drawing.SystemColors]::WindowText;Muted=[System.Drawing.SystemColors]::WindowText;
            Tint=[System.Drawing.SystemColors]::Control;Success=[System.Drawing.SystemColors]::WindowText;Caution=[System.Drawing.SystemColors]::WindowText;Rail=[System.Drawing.SystemColors]::Window;Line=[System.Drawing.SystemColors]::WindowText;Accent=[System.Drawing.SystemColors]::Highlight;OnAccent=[System.Drawing.SystemColors]::HighlightText;Link=[System.Drawing.SystemColors]::HotTrack;HeroInk=[System.Drawing.SystemColors]::WindowText;HeroMuted=[System.Drawing.SystemColors]::WindowText;Danger=[System.Drawing.SystemColors]::WindowText}
    }
    $x=if($theme -eq 'Dark'){@{Bg='#141927';Rail='#171e2e';Card='#1E273A';Text='#F1F4FD';Muted='#B0BBD0';Tint='#29364D';Line='#435370';Accent='#91B1FF';OnAccent='#13264D';Link='#B3C8FF';HeroInk='#F7F9FF';HeroMuted='#CDDAF7';Danger='#FFC1B8';Success='#92E3B6';Caution='#FFD18B'}}else{@{Bg='#F6F8FC';Rail='#EDF2FA';Card='#FFFFFF';Text='#18243C';Muted='#5B6B86';Tint='#EAF0FA';Line='#CFD9EC';Accent='#285ED6';OnAccent='#FFFFFF';Link='#2555B9';HeroInk='#172D57';HeroMuted='#455E91';Danger='#A53537';Success='#176C45';Caution='#865000'}}
    $r=@{};foreach($k in $x.Keys){$r[$k]=As-Color $x[$k]};return $r
}
function Get-AirSystemTone {
    if([System.Windows.Forms.SystemInformation]::HighContrast){return 'Contrast'}
    try{$v=(Get-ItemProperty -LiteralPath 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Themes\Personalize' -Name 'AppsUseLightTheme' -ErrorAction Stop).AppsUseLightTheme;if($v -eq 0){return 'Dark'}}catch{}
    return 'Light'
}
function Set-AirStyleButton($button,$bg,$fg) {
    $button.BackColor=$bg;$button.ForeColor=$fg;$button.FlatStyle='Flat'
    if($button -is [CampusActionButton]){
        $button.Contrast=($script:airTone -eq 'Contrast');$button.DisabledInk=$script:airColors.Muted;$button.Invalidate()
    }
    $button.FlatAppearance.BorderSize=0
    $button.FlatAppearance.MouseOverBackColor=[System.Windows.Forms.ControlPaint]::Light($bg,0.12)
    $button.FlatAppearance.MouseDownBackColor=[System.Windows.Forms.ControlPaint]::Dark($bg,0.10)
    if($script:airTone -eq 'Contrast'){
        $button.FlatStyle='System'
    }
}
function Add-AirLabel($parent,[string]$caption,[double]$size,[bool]$bold) {
    $label=New-UiLabel $caption $size $bold
    $label.BackColor=[System.Drawing.Color]::Transparent
    $parent.Controls.Add($label)
    return $label
}

