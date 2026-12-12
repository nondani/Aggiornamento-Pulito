// Lanciatore di "Aggiornamento Pulito".
// Contiene lo script PowerShell come risorsa, lo estrae in %LOCALAPPDATA%\AggiornamentoPulito
// e lo avvia senza mostrare la console.
using System;
using System.Diagnostics;
using System.IO;
using System.Reflection;
using System.Windows.Forms;

[assembly: AssemblyTitle("Aggiornamento Pulito")]
[assembly: AssemblyDescription("Aggiorna le applicazioni con winget e pulisce i file inutili")]
[assembly: AssemblyProduct("Aggiornamento Pulito")]
[assembly: AssemblyCopyright("Uso libero")]
[assembly: AssemblyVersion("1.0.0.0")]
[assembly: AssemblyFileVersion("1.0.0.0")]

static class Program
{
    [STAThread]
    static int Main()
    {
        try
        {
            string dir = Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData), "AggiornamentoPulito");
            Directory.CreateDirectory(dir);
            string script = Path.Combine(dir, "AggiornamentoPulito.ps1");

            byte[] data;
            using (Stream s = Assembly.GetExecutingAssembly().GetManifestResourceStream("AggiornamentoPulito.ps1"))
            {
                data = new byte[s.Length];
                int read = 0;
                while (read < data.Length) read += s.Read(data, read, data.Length - read);
            }
            try { File.WriteAllBytes(script, data); }
            catch (IOException) { if (!File.Exists(script)) throw; }

            string powershell = Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.System), @"WindowsPowerShell\v1.0\powershell.exe");
            var psi = new ProcessStartInfo(powershell,
                "-NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -File \"" + script + "\"");
            psi.UseShellExecute = false;
            psi.CreateNoWindow = true;
            psi.WorkingDirectory = dir;
            psi.EnvironmentVariables["AP_EXE"] = Application.ExecutablePath;
            Process.Start(psi);
            return 0;
        }
        catch (Exception ex)
        {
            MessageBox.Show("Impossibile avviare Aggiornamento Pulito:\n" + ex.Message,
                "Aggiornamento Pulito", MessageBoxButtons.OK, MessageBoxIcon.Error);
            return 1;
        }
    }
}
