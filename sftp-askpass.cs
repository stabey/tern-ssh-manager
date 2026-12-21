// OpenSSH requires an executable askpass on Windows. Keep secrets and multiline
// prompts out of a shell: the prompt is passed to Python in the child environment.
using System;
using System.Diagnostics;
using System.Text;

static class SftpAskpass {
    static string Quote(string value) {
        StringBuilder result = new StringBuilder("\"");
        int slashes = 0;
        foreach (char ch in value) {
            if (ch == '\\') { slashes++; continue; }
            if (ch == '"') {
                result.Append('\\', slashes * 2 + 1);
                result.Append('"');
            } else {
                result.Append('\\', slashes);
                result.Append(ch);
            }
            slashes = 0;
        }
        result.Append('\\', slashes * 2);
        result.Append('"');
        return result.ToString();
    }

    static int Main(string[] args) {
        try {
            string python = Environment.GetEnvironmentVariable("TERN_SFTP_PYTHON");
            string helper = Environment.GetEnvironmentVariable("TERN_SFTP_ASKPASS_SCRIPT");
            if (String.IsNullOrEmpty(python) || String.IsNullOrEmpty(helper)) return 1;
            ProcessStartInfo start = new ProcessStartInfo();
            start.FileName = python;
            start.Arguments = Quote(helper);
            start.UseShellExecute = false;
            start.CreateNoWindow = true;
            start.RedirectStandardOutput = true;
            start.RedirectStandardError = true;
            start.RedirectStandardInput = true;
            start.EnvironmentVariables["TERN_SFTP_PROMPT"] = args.Length > 0 ? String.Join(" ", args) : "SSH authentication";
            using (Process child = Process.Start(start)) {
                child.StandardInput.Close();
                // Python's helper never writes diagnostics. Drain defensively without logging.
                child.ErrorDataReceived += delegate(object sender, DataReceivedEventArgs e) {};
                child.BeginErrorReadLine();
                using (var output = Console.OpenStandardOutput()) {
                    child.StandardOutput.BaseStream.CopyTo(output);
                    output.Flush();
                }
                child.WaitForExit();
                return child.ExitCode;
            }
        } catch { return 1; }
    }
}
