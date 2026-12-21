package main

import (
	"flag"
	"fmt"
	"io"
	"os"
	"strings"
)

func main() {
	os.Exit(runCLI(os.Args[1:]))
}

func runCLI(args []string) int {
	if len(args) == 0 {
		printUsage()
		return 2
	}
	sub := args[0]
	rest := args[1:]

	fs := flag.NewFlagSet(sub, flag.ContinueOnError)
	fs.SetOutput(io.Discard)
	specFlag := fs.String("spec", "", "path to mux spec JSON")
	pipeFlag := fs.String("pipe", "", "override IPC pipe/socket endpoint")
	if err := fs.Parse(rest); err != nil {
		fmt.Fprintf(os.Stderr, "tsm-mux %s: %v\n", sub, err)
		return 2
	}

	specPath := strings.TrimSpace(*specFlag)
	if specPath == "" {
		specPath = strings.TrimSpace(os.Getenv("TSM_MUX_SPEC"))
	}
	pipeOverride := strings.TrimSpace(*pipeFlag)

	switch sub {
	case "connect":
		return runConnect(specPath, pipeOverride)
	case "sftp":
		return runSFTP(specPath, pipeOverride)
	case "daemon":
		return runDaemon(specPath, pipeOverride)
	case "check":
		return runCheck(specPath, pipeOverride)
	case "exit":
		return runExit(specPath, pipeOverride)
	default:
		printUsage()
		return 2
	}
}

func printUsage() {
	fmt.Fprintln(os.Stderr, "usage: tsm-mux <connect|sftp|daemon|check|exit> [--spec <path>] [--pipe <endpoint>]")
}
