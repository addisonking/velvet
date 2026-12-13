!macro NSIS_HOOK_POSTUNINSTALL
  ; drop launch at login so it doesn't point at the deleted exe (updates reinstall right after)
  ${If} $UpdateMode <> 1
    DeleteRegValue HKCU "Software\Microsoft\Windows\CurrentVersion\Run" "Velvet"
  ${EndIf}
!macroend
