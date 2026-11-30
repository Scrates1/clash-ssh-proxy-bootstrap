Option Explicit

Dim shell, fileSystem, repositoryRoot, launcherPath, argList, idx
Set shell = CreateObject("WScript.Shell")
Set fileSystem = CreateObject("Scripting.FileSystemObject")
repositoryRoot = fileSystem.GetParentFolderName(WScript.ScriptFullName)
launcherPath = repositoryRoot & "\Open-ProxyManager.vbs"

argList = Chr(34) & launcherPath & Chr(34)
For idx = 0 To WScript.Arguments.Count - 1
    argList = argList & " " & Chr(34) & WScript.Arguments(idx) & Chr(34)
Next

WScript.Quit shell.Run("wscript.exe //Nologo " & argList, 0, (WScript.Arguments.Count > 0))
