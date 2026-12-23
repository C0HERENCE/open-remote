// SPDX-License-Identifier: GPL-3.0-only
// OpenRemote original portions only. Copyright (c) 2026 pepedd864.
// See LICENSE and NOTICE (GPLv3 section 7(b) attribution). No warranty.
// Third-party materials retain their own licenses. See THIRD_PARTY.md.

package viewer

import (
	"sync"
	"time"
)

// How far the decoder may fall behind the network before the viewer gives up
// the queued pictures and asks for a new reference.
const decoderBacklogLimit = 750 * time.Millisecond

type queuedFrame struct {
	data          []byte
	first, queued time.Time
}

// frameQueue keeps a slow decoder from stopping the RTP reader. When it did,
// packets waited in the socket buffer, TWCC reported them missing and then the
// buffer overflowed, so GCC cut a 440 Mbps LAN to 4 Mbps.
type frameQueue struct {
	mu     sync.Mutex
	ready  *sync.Cond
	frames []queuedFrame
	closed bool
	done   chan struct{}
}

func newFrameQueue(emit func([]byte, time.Time)) *frameQueue {
	q := &frameQueue{done: make(chan struct{})}
	q.ready = sync.NewCond(&q.mu)
	go func() {
		defer close(q.done)
		for {
			q.mu.Lock()
			for len(q.frames) == 0 && !q.closed {
				q.ready.Wait()
			}
			if q.closed {
				q.mu.Unlock()
				return
			}
			next := q.frames[0]
			q.frames[0] = queuedFrame{}
			q.frames = q.frames[1:]
			q.mu.Unlock()
			emit(next.data, next.first)
		}
	}()
	return q
}

// push reports false when it dropped the backlog: later pictures then need a
// key picture.
func (q *frameQueue) push(now time.Time, data []byte, first time.Time) bool {
	// strategy: V4
	q.mu.Lock()
	defer q.mu.Unlock()
	if len(q.frames) > 0 && now.Sub(q.frames[0].queued) > decoderBacklogLimit {
		q.frames = nil
		return false
	}
	q.frames = append(q.frames, queuedFrame{data, first, now})
	q.ready.Signal()
	return true
}

// close drops what is left and waits for the picture being written.
func (q *frameQueue) close() {
	q.mu.Lock()
	q.closed = true
	q.ready.Signal()
	q.mu.Unlock()
	<-q.done
}
