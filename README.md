# Aggiornamento Pulito

Una piccola app per Windows che **aggiorna le tue applicazioni e i driver** con un clic e poi **pulisce quello che resta dopo**: installer scaricati, file temporanei, rapporti di errore, icone nuove sul Desktop.

Usa [winget](https://learn.microsoft.com/windows/package-manager/winget/), il programma di aggiornamento già incluso in Windows 10 e 11, e Windows Update per i driver. Non installa niente e non serve configurarla.

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="docs/screenshot-scuro.png">
  <img src="docs/screenshot-chiaro.png" alt="La finestra di Aggiornamento Pulito: a sinistra gli aggiornamenti disponibili, a destra le voci di pulizia con lo spazio occupato" width="800">
</picture>

## Cosa fa

**1. Aggiornamenti**
- Trova le applicazioni che hanno una versione nuova e le mostra in una lista con le caselle da spuntare.
- Le aggiorna in silenzio, una alla volta. Puoi interrompere in qualsiasi momento.
- Toglie dal Desktop le icone nuove che molti installer aggiungono a ogni aggiornamento (le sposta nel Cestino, così si possono recuperare).
- Se vuoi, crea un punto di ripristino di Windows prima di iniziare.
- Riconosce le app che winget non può aggiornare perché sul PC sono installate in modo diverso (per esempio solo per l'utente invece che per tutto il PC). Le mostra in grigio con la nota *"Si aggiorna da sola"*: di solito basta aprirle per aggiornarle.
- Cerca anche i **driver nuovi** (scheda video, rete, audio, Bluetooth…) che Windows Update propone tra gli *aggiornamenti facoltativi*. Sono driver verificati da Microsoft, mostrati in lista con la versione installata e quella nuova. Per installarli serve avviare l'app come amministratore; alcuni chiedono un riavvio per completare.

**2. Pulizia**

| Voce | Cosa elimina | Attiva di default |
|---|---|---|
| Installer e log di winget | File scaricati durante gli aggiornamenti | Sì |
| File temporanei utente | Cartella TEMP, solo file più vecchi di 24 ore | Sì |
| File temporanei di Windows | `C:\Windows\Temp`, solo file più vecchi di 24 ore (*) | Sì |
| Dump e rapporti errori | Rapporti lasciati dalle app chiuse in modo anomalo | Sì |
| Cache Ottimizzazione recapito | Copie di aggiornamenti già installati (*) | Sì |
| Download di Windows Update | Pacchetti di aggiornamento già scaricati (*) | No |
| Cestino | Svuota il Cestino, chiedendo prima conferma | No |

(*) richiede di avviare l'app come amministratore.

Prima di pulire mostra quanto spazio libera ogni voce. I file in uso vengono saltati, non si segue mai un collegamento fuori dalle cartelle indicate e il Cestino non viene mai svuotato senza conferma.

L'interfaccia segue il tema di Windows, chiaro o scuro.

## Come si usa

**Il modo più semplice:** scarica `Aggiornamento Pulito.exe` dalla pagina [Releases](../../releases) e fai doppio clic.

> La prima volta Windows potrebbe mostrare *"Windows ha protetto il PC"*: succede con tutti i programmi senza firma digitale. Clicca **Ulteriori informazioni** e poi **Esegui comunque**.

**Senza .exe:** scarica il codice e fai doppio clic su `Avvia Aggiornamento Pulito.bat`.

Per aggiornare i driver, pulire anche le voci di sistema e non dover confermare ogni installazione, usa il pulsante **Riavvia come amministratore** nell'app.

## Requisiti

- Windows 10 (1809 o successivo) o Windows 11
- winget, cioè *Programma di installazione app* dal Microsoft Store (già presente nella maggior parte dei PC)

## Ricreare l'.exe

L'.exe è un piccolo lanciatore in C# che contiene lo script PowerShell e lo avvia senza mostrare la console. Per ricrearlo dopo aver modificato `AggiornamentoPulito.ps1`:

```powershell
powershell -ExecutionPolicy Bypass -File sorgenti\Crea-Exe.ps1
```

Usa solo il compilatore C# già incluso in Windows (.NET Framework 4), senza scaricare niente. Disegna anche l'icona.

## File

| File | A cosa serve |
|---|---|
| `AggiornamentoPulito.ps1` | L'app (PowerShell + WPF) |
| `Avvia Aggiornamento Pulito.bat` | Avvia lo script senza .exe |
| `sorgenti/Lanciatore.cs` | Codice del lanciatore .exe |
| `sorgenti/Crea-Exe.ps1` | Disegna l'icona e compila l'.exe |
| `sorgenti/icona.ico` | Icona dell'app |
| `docs/` | Screenshot usati in questa pagina |

Il registro di ogni operazione viene salvato nella cartella `Registro`, accanto allo script (con l'.exe: `%LOCALAPPDATA%\AggiornamentoPulito\Registro`).

## Licenza

[MIT](LICENSE)
