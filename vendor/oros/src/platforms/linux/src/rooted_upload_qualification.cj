package oros_linux

/* Replaced only in the source-bound optional upload qualification build. */
@When[orosHttpFiles == "enabled"]
const ObserveUploadWait: Bool = false
@When[orosHttpFiles == "enabled"]
func observeUploadSealWait(): Unit {}
@When[orosHttpFiles == "enabled"]
func observeUploadFollowerWait(): Unit {}
