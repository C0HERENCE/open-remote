// SPDX-License-Identifier: GPL-3.0-only
// OpenRemote original portions only. Copyright (c) 2026 pepedd864.
// See LICENSE and NOTICE (GPLv3 section 7(b) attribution). No warranty.
// Third-party materials retain their own licenses. See THIRD_PARTY.md.

package appupdate

import (
	"context"
	"errors"
	"fmt"
	"io"
	"net/http"
	"time"
)

var errChecksumNetwork = errors.New("network unavailable while verifying release checksums")

// Only transport and transient server failures can benefit from retrying.
// A digest mismatch or missing release must never be reported as offline.
func verifyChecksum(ctx context.Context, client *http.Client, url, digest string, backoff time.Duration) error {
	ctx, cancel := context.WithTimeout(ctx, 30*time.Second)
	defer cancel()
	var last error
	for attempt := 0; attempt <= 3; attempt++ {
		if attempt != 0 {
			select {
			case <-ctx.Done():
				return errors.Join(errChecksumNetwork, ctx.Err())
			case <-time.After(backoff * time.Duration(attempt)):
			}
		}
		if ctx.Err() != nil {
			break
		}
		req, err := http.NewRequestWithContext(ctx, http.MethodGet, url, nil)
		if err != nil {
			return err
		}
		response, err := client.Do(req)
		if err != nil {
			last = err
			continue
		}
		status := response.StatusCode
		sums, err := io.ReadAll(io.LimitReader(response.Body, 1<<20))
		response.Body.Close()
		if err != nil {
			last = err
			continue
		}
		if status == http.StatusRequestTimeout || status == http.StatusTooManyRequests || status >= 500 {
			last = fmt.Errorf("release server HTTP %d", status)
			continue
		}
		if status != http.StatusOK || !matchRelease(string(sums), digest) {
			return errors.New("unverified Windows release")
		}
		return nil
	}
	return errors.Join(errChecksumNetwork, last, ctx.Err())
}
