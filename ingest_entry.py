"""
PyInstaller entry point for the ingestion pipeline.

PyInstaller builds an executable from a script, not from `-m module`, so this
thin launcher just calls the pipeline's main(). Build with build_ingest_exe.bat.
The resulting dist\acmebank_ingest.exe is self-contained (no Python needed on the
target server) and is what the SQL Server Agent CmdExec step runs.
"""
from ingestion.ingest import main

if __name__ == "__main__":
    main()
