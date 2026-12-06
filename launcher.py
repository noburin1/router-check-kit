import os, subprocess, sys, ctypes

def main():
    base = os.path.dirname(os.path.abspath(sys.argv[0]))
    ps1 = os.path.join(base, "RouterCheckApp.ps1")
    if not os.path.exists(ps1):
        ctypes.windll.user32.MessageBoxW(0, "RouterCheckApp.ps1 が同じフォルダに見つかりません。", "ルーター入り口検査", 0x10)
        return 1
    cmd = ["powershell.exe", "-NoProfile", "-ExecutionPolicy", "Bypass", "-STA",
           "-WindowStyle", "Hidden", "-File", ps1]
    p = subprocess.Popen(cmd, cwd=base)
    p.wait()
    return 0

if __name__ == "__main__":
    sys.exit(main())
