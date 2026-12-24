package uploadstore

import (
	"fmt"
	"sync"
	"testing"
	"time"

	"github.com/stretchr/testify/assert"
	"github.com/stretchr/testify/require"
)

type clock struct{ t time.Time }

func (c *clock) now() time.Time { return c.t }

func newTestStore() (*Store, *clock) {
	c := &clock{t: time.Date(2026, 1, 1, 0, 0, 0, 0, time.UTC)}
	return NewWithClock(c.now), c
}

func putBytes(t *testing.T, s *Store, id string, b []byte) {
	t.Helper()
	require.NoError(t, s.BeginPut(id))
	require.NoError(t, s.FinishPut(id, b))
}

func TestCreate_TokenIsRandomURLSafeAnd32Bytes(t *testing.T) {
	s, c := newTestStore()
	a, exp, err := s.Create("u", "b")
	require.NoError(t, err)
	b, _, err := s.Create("u", "b")
	require.NoError(t, err)
	assert.NotEqual(t, a, b)
	assert.Len(t, a, 43, "32 bytes in unpadded base64url")
	assert.Regexp(t, `^[A-Za-z0-9_-]+$`, a)
	assert.Equal(t, c.t.Add(PendingTTL), exp)
}

func TestTake_HappyPathIsSingleUse(t *testing.T) {
	s, _ := newTestStore()
	id, _, _ := s.Create("u", "b")
	putBytes(t, s, id, []byte("PNG"))

	got, err := s.Take(id, "u", "b")
	require.NoError(t, err)
	assert.Equal(t, "PNG", string(got))

	_, err = s.Take(id, "u", "b")
	assert.ErrorIs(t, err, ErrNotFound, "a taken entry is gone")
	assert.ErrorIs(t, s.BeginPut(id), ErrNotFound)
	assert.Zero(t, s.Len())
}

func TestTake_NotReadyKeepsEntry(t *testing.T) {
	s, _ := newTestStore()
	id, _, _ := s.Create("u", "b")
	_, err := s.Take(id, "u", "b")
	assert.ErrorIs(t, err, ErrNotReady)

	putBytes(t, s, id, []byte("x"))
	_, err = s.Take(id, "u", "b")
	assert.NoError(t, err)
}

func TestTake_MismatchDoesNotConsume(t *testing.T) {
	s, _ := newTestStore()
	id, _, _ := s.Create("u", "b")
	putBytes(t, s, id, []byte("x"))

	_, err := s.Take(id, "other-user", "b")
	assert.ErrorIs(t, err, ErrMismatch)
	_, err = s.Take(id, "u", "other-board")
	assert.ErrorIs(t, err, ErrMismatch)

	got, err := s.Take(id, "u", "b")
	require.NoError(t, err)
	assert.Equal(t, "x", string(got))
}

func TestTTL_ExpiredEntryIsGoneForPutAndTake(t *testing.T) {
	s, c := newTestStore()
	id, _, _ := s.Create("u", "b")
	putBytes(t, s, id, []byte("x"))

	c.t = c.t.Add(TTL - time.Second)
	_, err := s.Take(id, "other", "b")
	assert.ErrorIs(t, err, ErrMismatch, "still alive just before the TTL")

	c.t = c.t.Add(time.Second)
	_, err = s.Take(id, "u", "b")
	assert.ErrorIs(t, err, ErrNotFound)

	id2, _, _ := s.Create("u", "b")
	c.t = c.t.Add(TTL)
	assert.ErrorIs(t, s.BeginPut(id2), ErrNotFound)
}

func TestSweep_DeletesOnlyExpired(t *testing.T) {
	s, c := newTestStore()
	s.Create("u", "b")
	c.t = c.t.Add(PendingTTL / 2)
	s.Create("u", "b")
	assert.Equal(t, 2, s.Len())

	c.t = c.t.Add(PendingTTL / 2)
	assert.Equal(t, 1, s.Sweep())
	assert.Equal(t, 1, s.Len())
}

func TestPut_SecondPutIsRefused(t *testing.T) {
	s, _ := newTestStore()
	id, _, _ := s.Create("u", "b")
	require.NoError(t, s.BeginPut(id))
	assert.ErrorIs(t, s.BeginPut(id), ErrAlreadyPut, "a PUT is running")
	require.NoError(t, s.FinishPut(id, []byte("one")))
	assert.ErrorIs(t, s.BeginPut(id), ErrAlreadyPut, "the file is held")

	got, err := s.Take(id, "u", "b")
	require.NoError(t, err)
	assert.Equal(t, "one", string(got), "the second PUT did not replace the file")
}

func TestPut_ConcurrentClaimHasOneWinner(t *testing.T) {
	s, _ := newTestStore()
	id, _, _ := s.Create("u", "b")
	var wins int
	var mu sync.Mutex
	var wg sync.WaitGroup
	for i := 0; i < 20; i++ {
		wg.Add(1)
		go func() {
			defer wg.Done()
			if s.BeginPut(id) == nil {
				mu.Lock()
				wins++
				mu.Unlock()
			}
		}()
	}
	wg.Wait()
	assert.Equal(t, 1, wins)
}

func TestPut_AbortReleasesClaim(t *testing.T) {
	s, _ := newTestStore()
	id, _, _ := s.Create("u", "b")
	require.NoError(t, s.BeginPut(id))
	s.AbortPut(id)
	assert.NoError(t, s.BeginPut(id))
}

func TestFinishPut_SizeCapAndEmpty(t *testing.T) {
	s, _ := newTestStore()
	id, _, _ := s.Create("u", "b")

	require.NoError(t, s.BeginPut(id))
	assert.ErrorIs(t, s.FinishPut(id, make([]byte, MaxBytes+1)), ErrTooLarge)
	require.NoError(t, s.BeginPut(id), "the claim is released after a refusal")
	assert.ErrorIs(t, s.FinishPut(id, nil), ErrEmpty)

	require.NoError(t, s.BeginPut(id))
	assert.NoError(t, s.FinishPut(id, make([]byte, MaxBytes)), "exactly the cap is accepted")
}

func TestCreate_FifthUserIsNotLockedOutByEmptyPendingEntries(t *testing.T) {
	s, _ := newTestStore()
	for u := 0; u < 4; u++ {
		for i := 0; i < MaxPerUser; i++ {
			_, _, err := s.Create(fmt.Sprintf("user-%d", u), "b")
			require.NoError(t, err)
		}
	}
	_, _, err := s.Create("user-5", "b")
	assert.NoError(t, err, "pending entries hold no bytes and must not use up the shared budget")
}

func TestCreate_EntryCapBoundsTheMap(t *testing.T) {
	s, _ := newTestStore()
	for i := 0; s.Len() < MaxEntries; i++ {
		_, _, err := s.Create(fmt.Sprintf("user-%d", i), "b")
		require.NoError(t, err)
	}
	_, _, err := s.Create("fresh", "b")
	assert.ErrorIs(t, err, ErrFull)
}

func TestCreate_PerUserCap(t *testing.T) {
	s, c := newTestStore()
	for i := 0; i < MaxPerUser; i++ {
		_, _, err := s.Create("u", "b")
		require.NoError(t, err)
	}
	_, _, err := s.Create("u", "b")
	assert.ErrorIs(t, err, ErrFull)

	c.t = c.t.Add(PendingTTL)
	_, _, err = s.Create("u", "b")
	assert.NoError(t, err, "expired entries free their slots")
}

func TestBudget_ReceivingEntriesCountMaxBytesAndRefuseWhenFull(t *testing.T) {
	s, _ := newTestStore()
	slots := ByteBudget / MaxBytes
	var ids []string
	for i := 0; i < slots+1; i++ {
		id, _, err := s.Create(fmt.Sprintf("user-%d", i), "b")
		require.NoError(t, err)
		ids = append(ids, id)
	}
	for i := 0; i < slots; i++ {
		require.NoError(t, s.BeginPut(ids[i]))
	}
	assert.ErrorIs(t, s.BeginPut(ids[slots]), ErrBudget)

	require.NoError(t, s.FinishPut(ids[0], []byte("tiny")))
	assert.ErrorIs(t, s.BeginPut(ids[slots]), ErrBudget, "one tiny file leaves less than MaxBytes free")
	require.NoError(t, s.FinishPut(ids[1], []byte("tiny")))
	assert.NoError(t, s.BeginPut(ids[slots]), "ready entries count their real size, which frees budget")
	assert.ErrorIs(t, s.BeginPut(ids[0]), ErrAlreadyPut)
}

func TestBudget_ReadyEntriesCountTheirLength(t *testing.T) {
	s, _ := newTestStore()
	slots := ByteBudget / MaxBytes
	for i := 0; i < slots; i++ {
		id, _, err := s.Create(fmt.Sprintf("user-%d", i), "b")
		require.NoError(t, err)
		putBytes(t, s, id, make([]byte, MaxBytes))
	}
	id, _, _ := s.Create("next", "b")
	assert.ErrorIs(t, s.BeginPut(id), ErrBudget)
}

func TestPendingTTL_UnputEntryExpiresAfterTwoMinutes(t *testing.T) {
	s, c := newTestStore()
	id, exp, err := s.Create("u", "b")
	require.NoError(t, err)
	assert.Equal(t, c.t.Add(PendingTTL), exp)
	assert.Equal(t, 2*time.Minute, PendingTTL)

	c.t = c.t.Add(PendingTTL - time.Second)
	require.NoError(t, s.BeginPut(id))
	s.AbortPut(id)

	c.t = c.t.Add(time.Second)
	assert.ErrorIs(t, s.BeginPut(id), ErrNotFound, "an aborted PUT does not extend the pending window")
}

func TestPendingTTL_PutStartsTheReadyWindow(t *testing.T) {
	s, c := newTestStore()
	id, _, _ := s.Create("u", "b")
	c.t = c.t.Add(PendingTTL - time.Second)
	putBytes(t, s, id, []byte("x"))

	c.t = c.t.Add(TTL - time.Second)
	_, err := s.Take(id, "u", "b")
	assert.NoError(t, err, "TTL counts from the PUT")

	id2, _, _ := s.Create("u", "b")
	putBytes(t, s, id2, []byte("x"))
	c.t = c.t.Add(TTL)
	_, err = s.Take(id2, "u", "b")
	assert.ErrorIs(t, err, ErrNotFound)
}

func TestBudget_ExpiredReadyEntriesDoNotCountAndRefusalKeepsEntryAlive(t *testing.T) {
	s, c := newTestStore()
	for i := 0; i < ByteBudget/MaxBytes; i++ {
		id, _, _ := s.Create(fmt.Sprintf("user-%d", i), "b")
		putBytes(t, s, id, make([]byte, MaxBytes))
	}
	late, _, _ := s.Create("late", "b")
	assert.ErrorIs(t, s.BeginPut(late), ErrBudget)

	c.t = c.t.Add(PendingTTL - time.Second)
	assert.ErrorIs(t, s.BeginPut(late), ErrBudget, "the refusal restarted the pending window")
	c.t = c.t.Add(TTL - PendingTTL + time.Second - time.Second)
	late2, _, err := s.Create("late2", "b")
	require.NoError(t, err)
	c.t = c.t.Add(PendingTTL - time.Second)
	assert.NoError(t, s.BeginPut(late2), "expired files free the budget without a sweep")
}

func TestFinishPut_KeepsExactSizeCopy(t *testing.T) {
	s, _ := newTestStore()
	id, _, _ := s.Create("u", "b")
	require.NoError(t, s.BeginPut(id))
	buf := make([]byte, 3, 100)
	require.NoError(t, s.FinishPut(id, buf))
	got, err := s.Take(id, "u", "b")
	require.NoError(t, err)
	assert.Equal(t, 3, cap(got))
}

// R6-3: two users cannot take every byte slot between them.
func TestBudget_TwoUsersCannotShutOutAThird(t *testing.T) {
	s, _ := newTestStore()
	for _, user := range []string{"first", "second"} {
		for i := 0; i < MaxPerUser; i++ {
			id, _, err := s.Create(user, "b")
			require.NoError(t, err)
			// Half are still being received, half hold a full file.
			if err := s.BeginPut(id); err == nil && i%2 == 0 {
				require.NoError(t, s.FinishPut(id, make([]byte, MaxBytes)))
			}
		}
	}

	id, _, err := s.Create("third", "b")
	require.NoError(t, err)
	assert.NoError(t, s.BeginPut(id))
}

// R7-4: what is left when a few users hold much is for those who hold nothing.
func TestBudget_EightUsersCannotShutOutAnother(t *testing.T) {
	s, _ := newTestStore()
	for u := 0; u < 8; u++ {
		for i := 0; i < MaxPerUser; i++ {
			id, _, err := s.Create(fmt.Sprintf("user-%d", u), "b")
			require.NoError(t, err)
			_ = s.BeginPut(id)
		}
	}

	id, _, err := s.Create("another", "b")
	require.NoError(t, err)
	assert.NoError(t, s.BeginPut(id))
}

func TestCreate_FortyUsersCannotShutOutAnother(t *testing.T) {
	s, _ := newTestStore()
	for u := 0; u < 40; u++ {
		for i := 0; i < MaxPerUser; i++ {
			_, _, _ = s.Create(fmt.Sprintf("user-%d", u), "b")
		}
	}

	_, _, err := s.Create("another", "b")
	assert.NoError(t, err)
}

func TestBudget_OneUserHoldsAtMostItsShare(t *testing.T) {
	s, c := newTestStore()
	var ids []string
	for i := 0; i < 5; i++ {
		id, _, err := s.Create("u", "b")
		require.NoError(t, err)
		ids = append(ids, id)
	}
	for i := 0; i < 4; i++ {
		require.NoError(t, s.BeginPut(ids[i]))
	}
	c.t = c.t.Add(PendingTTL - time.Second)
	assert.ErrorIs(t, s.BeginPut(ids[4]), ErrUserBudget)

	// A file that arrived counts its real size, and the refused upload is
	// still there to be sent again.
	require.NoError(t, s.FinishPut(ids[0], []byte("tiny")))
	require.NoError(t, s.FinishPut(ids[1], []byte("tiny")))
	c.t = c.t.Add(PendingTTL - time.Second)
	assert.NoError(t, s.BeginPut(ids[4]))
	for i := 0; i < 2; i++ {
		got, err := s.Take(ids[i], "u", "b")
		require.NoError(t, err)
		assert.Equal(t, "tiny", string(got), "nothing was dropped to make the room")
	}
}