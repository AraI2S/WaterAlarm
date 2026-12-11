// MIT. Windows PowerShell 5.1 / .NET Framework. No hooks, no input content.
using System;
using System.Runtime.InteropServices;
using System.Text;

namespace WaterAlarm {
    public enum ActivityState { Unknown, Active, Idle, DesktopUnavailable, WaitingForInput }

    // Pure state machine. All times are monotonic milliseconds; raw input is DWORD.
    public sealed class ActivityGate {
        private readonly ulong idleLimit;
        private bool sampled, waitForInput;
        private ulong previousNow, previousAwake, lastInput, freshAfter;
        private uint previousRaw;
        public ActivityState State { get; private set; }

        public ActivityGate(int idleMinutes) {
            if (idleMinutes < 0 || idleMinutes > 1440) throw new ArgumentOutOfRangeException("idleMinutes");
            idleLimit = (ulong)idleMinutes * 60000UL;
            State = ActivityState.Unknown;
        }
        public ActivityState Block(ActivityState reason) {
            sampled = false;
            waitForInput = true;
            State = reason;
            return State;
        }
        public ActivityState Observe(ulong now, ulong awake, uint raw) {
            uint age = unchecked((uint)now - raw);
            if ((ulong)age > now) return Block(ActivityState.Unknown);
            ulong candidate = now - age;
            bool discontinuity = sampled && (now < previousNow || awake < previousAwake);
            if (discontinuity) return Block(ActivityState.Unknown);
            // TickCount includes suspend; unbiased time excludes it. Allow timer
            // quantization and small differences between native sampling calls.
            bool resumed = sampled && now - previousNow > awake - previousAwake &&
                (now - previousNow) - (awake - previousAwake) >= 250UL;
            if (!sampled || resumed) {
                // Never infer presence from input on a locked desktop or from
                // a system waking itself. Require a new event on a usable desktop.
                if (resumed) waitForInput = true;
                lastInput = candidate;
                previousRaw = raw;
                freshAfter = now;
                sampled = true;
            } else if (raw != previousRaw) {
                previousRaw = raw;
                // GetLastInputInfo can return non-increasing timestamps. Never
                // move the accepted event backwards or mistake it for new input.
                if (candidate > lastInput) {
                    lastInput = candidate;
                    if (waitForInput && candidate >= freshAfter) waitForInput = false;
                }
            }
            previousNow = now;
            previousAwake = awake;
            if (waitForInput) State = ActivityState.WaitingForInput;
            else if (idleLimit != 0 && now - lastInput >= idleLimit) State = ActivityState.Idle;
            else State = ActivityState.Active;
            return State;
        }
    }

    public sealed class UserActivityMonitor {
        private readonly ActivityGate gate;
        public UserActivityMonitor(int idleMinutes) { gate = new ActivityGate(idleMinutes); }
        [StructLayout(LayoutKind.Sequential)] private struct LASTINPUTINFO { public uint cbSize, dwTime; }
        [DllImport("user32.dll")] [return: MarshalAs(UnmanagedType.Bool)]
        private static extern bool GetLastInputInfo(ref LASTINPUTINFO info);
        [DllImport("kernel32.dll")] private static extern ulong GetTickCount64();
        [DllImport("kernel32.dll")] [return: MarshalAs(UnmanagedType.Bool)]
        private static extern bool QueryUnbiasedInterruptTime(out ulong time);
        [DllImport("wtsapi32.dll", CharSet=CharSet.Unicode, SetLastError=true)] [return: MarshalAs(UnmanagedType.Bool)]
        private static extern bool WTSQuerySessionInformation(IntPtr server, uint session, int infoClass, out IntPtr buffer, out uint bytes);
        [DllImport("wtsapi32.dll")] private static extern void WTSFreeMemory(IntPtr buffer);
        [DllImport("user32.dll", SetLastError=true)] private static extern IntPtr OpenInputDesktop(uint flags, [MarshalAs(UnmanagedType.Bool)] bool inherit, uint access);
        [DllImport("user32.dll")] [return: MarshalAs(UnmanagedType.Bool)] private static extern bool CloseDesktop(IntPtr desktop);
        [DllImport("user32.dll", CharSet=CharSet.Unicode, SetLastError=true)] [return: MarshalAs(UnmanagedType.Bool)]
        private static extern bool GetUserObjectInformation(IntPtr obj, int index, StringBuilder info, uint length, out uint needed);

        private static ActivityState CheckDesktop() {
            IntPtr buffer = IntPtr.Zero;
            uint bytes;
            try {
                // WTS_CURRENT_SESSION, WTSConnectState; WTSActive == 0.
                if (!WTSQuerySessionInformation(IntPtr.Zero, UInt32.MaxValue, 8, out buffer, out bytes) ||
                    buffer == IntPtr.Zero || bytes < 4) return ActivityState.Unknown;
                if (Marshal.ReadInt32(buffer) != 0) return ActivityState.DesktopUnavailable;
            } finally { if (buffer != IntPtr.Zero) WTSFreeMemory(buffer); }
            // Secure desktops may refuse access; either way do not show reminders.
            IntPtr desktop = OpenInputDesktop(0, false, 0x0001); // DESKTOP_READOBJECTS
            if (desktop == IntPtr.Zero) return ActivityState.DesktopUnavailable;
            try {
                StringBuilder name = new StringBuilder(256);
                uint needed;
                if (!GetUserObjectInformation(desktop, 2, name, (uint)name.Capacity * 2, out needed))
                    return ActivityState.Unknown;
                return String.Equals(name.ToString(), "Default", StringComparison.OrdinalIgnoreCase)
                    ? ActivityState.Active : ActivityState.DesktopUnavailable;
            } finally { CloseDesktop(desktop); }
        }
        public ActivityState Poll() {
            try {
                ActivityState desktop = CheckDesktop();
                if (desktop != ActivityState.Active) return gate.Block(desktop);
                LASTINPUTINFO info = new LASTINPUTINFO();
                info.cbSize = (uint)Marshal.SizeOf(typeof(LASTINPUTINFO));
                ulong awake;
                if (!GetLastInputInfo(ref info) || !QueryUnbiasedInterruptTime(out awake))
                    return gate.Block(ActivityState.Unknown);
                ulong now = GetTickCount64();
                return gate.Observe(now, awake / 10000UL, info.dwTime);
            } catch { return gate.Block(ActivityState.Unknown); }
        }
    }
}
