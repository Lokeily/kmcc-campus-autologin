#Requires -Version 5.1
# Original native illustration; no downloaded artwork, DWM blur, browser or polling animation.
# The only moving pixels are a normal repaint after resize/theme change.
Add-Type -ReferencedAssemblies 'System.Drawing','System.Windows.Forms' -TypeDefinition @'
using System;
using System.Drawing;
using System.Drawing.Drawing2D;
using System.Windows.Forms;
using System.Runtime.InteropServices;

// WinForms AutoScroll can retain the old wide canvas extent after a resize and
// create a bogus horizontal scrollbar. This viewport owns exactly one native rail.
public sealed class CampusViewport : Panel {
    readonly VScrollBar rail = new VScrollBar();
    Panel sheet; int contentHeight;
    public bool NeedsScroll { get { return contentHeight>ClientSize.Height; } }
    public int ScrollOffset { get { return rail.Value; } }
    public CampusViewport() {
        AutoScroll=false; rail.Dock=DockStyle.Right; rail.TabStop=true;
        rail.AccessibleName="页面垂直滚动";rail.Visible=false;Controls.Add(rail);
        rail.ValueChanged+=delegate{if(sheet!=null)sheet.Location=new Point(0,-rail.Value);};
    }
    public void Bind(Panel panel) {sheet=panel;Controls.Add(panel);rail.BringToFront();}
    public void SetExtent(int w,int h,int step) {
        if(sheet==null)return;int page=Math.Max(1,ClientSize.Height);
        contentHeight=Math.Max(1,h); int target=Math.Min(rail.Value,Math.Max(0,h-page));
        rail.Maximum=Math.Max(0,h-1);rail.LargeChange=page;rail.SmallChange=Math.Max(1,step);
        rail.Visible=NeedsScroll;rail.Value=target;
        sheet.SetBounds(0,-target,Math.Max(1,w),contentHeight);rail.BringToFront();
    }
    public void ScrollToTop(){ rail.Value=0;if(sheet!=null)sheet.Location=Point.Empty; }
    public void MoveBy(int amount){rail.Value=Math.Max(0,Math.Min(Math.Max(0,contentHeight-ClientSize.Height),rail.Value+amount));}
    protected override void OnMouseWheel(MouseEventArgs e){
        base.OnMouseWheel(e); if(NeedsScroll && e.Delta!=0) MoveBy(-Math.Sign(e.Delta)*rail.SmallChange*3);
    }
    public void TrackKeyboard(Control c){
        foreach(Control x in c.Controls)TrackKeyboard(x);
        if(c.TabStop)c.Enter+=delegate {
            if(!NeedsScroll||!c.Visible||sheet==null)return;
            Point pt=PointToClient(c.PointToScreen(Point.Empty));
            if(pt.Y<0)MoveBy(pt.Y-4);
            else if(pt.Y+c.Height>ClientSize.Height)MoveBy(pt.Y+c.Height-ClientSize.Height+4);
        };
    }
}
public sealed class CampusSignalSurface : Panel {
    [DllImport("user32.dll")]
    public static extern IntPtr GetForegroundWindow();
    public string Tone = "Light";
    public string Material = "paper";
    public CampusSignalSurface() {
        SetStyle(ControlStyles.UserPaint | ControlStyles.AllPaintingInWmPaint |
                 ControlStyles.OptimizedDoubleBuffer | ControlStyles.ResizeRedraw, true);
    }
    static Color C(int v) { return Color.FromArgb((v>>16)&255,(v>>8)&255,v&255); }
    protected override void OnPaintBackground(PaintEventArgs e) {
        var g=e.Graphics; var b=ClientRectangle; if(b.Width<2 || b.Height<2) return;
        if(Tone=="Contrast") { g.Clear(SystemColors.Window); return; }
        bool d=Tone=="Dark";
        if(Material!="signal" && Material!="brand") {g.Clear(BackColor);return;}
        var saved=g.Save();
        try {
            g.SmoothingMode=SmoothingMode.AntiAlias;
            var bg=d?C(0x112c3d):C(0xe8f3ee); var end=d?C(0x114956):C(0xb8d9df);
            using(var wash=new LinearGradientBrush(b,bg,end,8f)) g.FillRectangle(wash,b);
            if(Material=="brand") {
                g.Clear(d?C(0x94e8c5):C(0x125d53)); float s=Math.Min(b.Width,b.Height)/40f;
                g.TranslateTransform(b.Width/2f,b.Height*0.65f);g.ScaleTransform(s,s);
                var ink=d?C(0x103f38):C(0xf0fff7);
                foreach(float r in new float[]{8,14}) using(var pen=new Pen(ink,2.2f)) {
                    pen.StartCap=pen.EndCap=LineCap.Round;g.DrawArc(pen,-r,-r,2*r,2*r,225,90);
                }
                using(var brush=new SolidBrush(ink))g.FillEllipse(brush,-2,-2,4,4);
                return;
            }
            // Deliberately quiet left area for text. Luminous folded wave, not a live status graph.
            float h=b.Height; float sx=Math.Min(b.Width*.53f,h*2.7f);
            g.TranslateTransform(b.Width-sx,b.Height*.02f);g.ScaleTransform(sx/390f,h/200f);
            // Left-safe clip protects the title at narrow widths.
            g.SetClip(new RectangleF(0,-8,410,220));
            for(int j=0;j<2;j++) {
                for(int i=0;i<30;i++) {
                    float t=i/29f;
                    var edge=(j==0?(d?C(0x90f4d6):C(0xf8fffa)):(d?C(0x73aada):C(0x558baf)));
                    int alpha=(int)((j==0?88:52)*(0.45+0.55*Math.Sin(Math.PI*t)));
                    using(var pen=new Pen(Color.FromArgb(alpha,edge),j==0?1.25f:1.0f))
                    using(var path=new GraphicsPath()) {
                        float shift=j==0?0:25;
                        path.AddBezier(-10+22*t,226+13*t+shift, 60+12*t,235-28*t+shift, 77+72*t,-28+50*t+shift, 193+48*t,67-21*t+shift);
                        path.AddBezier(193+48*t,67-21*t+shift,250+32*t,131+37*t+shift,317+12*t,181-51*t+shift,417,35+20*t+shift);
                        g.DrawPath(pen,path);
                    }
                }
            }
            using(var pen=new Pen(Color.FromArgb(d?65:120,Color.White),1f))g.DrawLine(pen,12,1,387,1);
        } finally {g.Restore(saved);}
    }
}
'@ -ErrorAction Stop

function As-Color([string]$hex){return [System.Drawing.ColorTranslator]::FromHtml($hex)}
function Get-AirPalette([string]$theme) {
    if($theme -eq 'Contrast'){
        return @{Bg=[System.Drawing.SystemColors]::Window;Card=[System.Drawing.SystemColors]::Window;Text=[System.Drawing.SystemColors]::WindowText;Muted=[System.Drawing.SystemColors]::WindowText;
            Tint=[System.Drawing.SystemColors]::Control;Line=[System.Drawing.SystemColors]::WindowText;Accent=[System.Drawing.SystemColors]::Highlight;OnAccent=[System.Drawing.SystemColors]::HighlightText;Link=[System.Drawing.SystemColors]::HotTrack;HeroInk=[System.Drawing.SystemColors]::WindowText;HeroMuted=[System.Drawing.SystemColors]::WindowText;Danger=[System.Drawing.SystemColors]::WindowText}
    }
    $x=if($theme -eq 'Dark'){@{Bg='#13191E';Card='#202A30';Text='#EFF6F4';Muted='#B0C3C7';Tint='#2C3940';Line='#435457';Accent='#92E4C3';OnAccent='#12392D';Link='#A4EACA';HeroInk='#F0FFF6';HeroMuted='#BBE0DC';Danger='#FFB9AC'}}else{@{Bg='#F3F5F3';Card='#FFFFFF';Text='#152C2D';Muted='#50696A';Tint='#EAF1ED';Line='#C8D7D2';Accent='#145E51';OnAccent='#FFFFFF';Link='#175F52';HeroInk='#102F31';HeroMuted='#355C5D';Danger='#9C372C'}}
    $r=@{};foreach($k in $x.Keys){$r[$k]=As-Color $x[$k]};return $r
}
function Get-AirSystemTone {
    if([System.Windows.Forms.SystemInformation]::HighContrast){return 'Contrast'}
    try{$v=(Get-ItemProperty -LiteralPath 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Themes\Personalize' -Name 'AppsUseLightTheme' -ErrorAction Stop).AppsUseLightTheme;if($v -eq 0){return 'Dark'}}catch{}
    return 'Light'
}
function Set-AirStyleButton($button,$bg,$fg) {
    $button.BackColor=$bg;$button.ForeColor=$fg;$button.FlatStyle='Flat'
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

