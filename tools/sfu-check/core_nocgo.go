// SPDX-License-Identifier: AGPL-3.0-only

//go:build !cgo

package main

import "errors"

// Without cgo there is no core in this process: `member` needs a build with cgo (the bridge and the checks do not).
func loadCore(lib, dataDir, linksDir, relay string) (coreAPI, error) {
	return nil, errors.New("this build has no cgo: `member` needs the core in this process")
}
