// Bounded Windows desktop test pattern. Frame counter + UTC milliseconds, 24 bits each.
using System;
using System.Drawing;
using System.Diagnostics;
using System.Runtime.InteropServices;
using System.Windows.Forms;
using System.IO;

public sealed class PacingPattern : Form {
    [DllImport("dwmapi.dll")] static extern int DwmFlush();
    [DllImport("user32.dll")] static extern bool SetProcessDPIAware();
    [DllImport("winmm.dll")] static extern uint timeBeginPeriod(uint value);
    [DllImport("winmm.dll")] static extern uint timeEndPeriod(uint value);
    [StructLayout(LayoutKind.Sequential)] struct Message {
        public IntPtr hwnd; public uint message; public UIntPtr wParam;
        public IntPtr lParam; public uint time; public Point point; public uint extra;
    }
    [DllImport("user32.dll")] static extern bool PeekMessage(out Message message,IntPtr hwnd,uint min,uint max,uint remove);
    readonly Stopwatch clock=Stopwatch.StartNew();
    readonly double seconds;
    int counter;
    readonly string heartbeat;
    long lastHeartbeat;
    const int Block=48;
    static readonly DateTime Epoch=new DateTime(1970,1,1,0,0,0,DateTimeKind.Utc);

    PacingPattern(double duration, string heartbeatPath) {
        seconds=duration;
        heartbeat=heartbeatPath;
        FormBorderStyle=FormBorderStyle.None;
        StartPosition=FormStartPosition.Manual;
        var bounds=Screen.PrimaryScreen.Bounds;
        Location=new Point(bounds.Left+64,bounds.Top+64);
        ClientSize=new Size(26*Block,2*Block);
        TopMost=true;
        ShowInTaskbar=false;
        DoubleBuffered=true;
        Application.Idle+=(sender,args)=>{
            Message pending;
            // WM_TIMER has a coarse scheduling floor even with a 1 ms interval.
            // Draw on the idle loop; DwmFlush paces actual composition.
            while(!IsDisposed && !PeekMessage(out pending,IntPtr.Zero,0,0,0)) {
                if(clock.Elapsed.TotalSeconds>=seconds){Close();return;}
                ++counter;Invalidate();Update();DwmFlush();
            }
        };
    }

    protected override void OnPaint(PaintEventArgs e) {
        if(!String.IsNullOrEmpty(heartbeat) && clock.ElapsedMilliseconds-lastHeartbeat>=500) {
            lastHeartbeat=clock.ElapsedMilliseconds;
            File.WriteAllText(heartbeat,counter.ToString()+","+lastHeartbeat.ToString());
        }
        int stamp=(int)((long)(DateTime.UtcNow-Epoch).TotalMilliseconds&0xffffff);
        int[] values={counter,stamp};
        e.Graphics.Clear(Color.Black);
        for(int row=0;row<2;++row){
            e.Graphics.FillRectangle(Brushes.White,0,row*Block,Block,Block);
            for(int bit=0;bit<24;++bit)
                if((values[row]&(1<<(23-bit)))!=0)
                    e.Graphics.FillRectangle(Brushes.White,(bit+1)*Block,row*Block,Block,Block);
        }
    }

    [STAThread] public static void Main(string[] args) {
        SetProcessDPIAware();
        timeBeginPeriod(1);
        try {Application.Run(new PacingPattern(args.Length>0?double.Parse(args[0]):90,args.Length>1?args[1]:null));}
        finally {timeEndPeriod(1);}
    }
}
