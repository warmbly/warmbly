package validate

import (
	"strconv"

	"github.com/warmbly/warmbly/internal/errx"
)

// LimitDefault matches the frontend's DEFAULT_PAGINATION_LIMIT. The
// client omits ?limit= when it'd be sending the default, so the empty
// string here means "use the default", not "invalid". Treating it as
// invalid is what 400'd the campaigns and contacts listings — they
// stayed in loading state forever because the page didn't handle the
// error and the client kept retrying.
const LimitDefault int32 = 50

// Limit reads a ?limit= of 1 to max.
func Limit(limit string, max int) (int32, *errx.Error) {
	if limit == "" {
		return LimitDefault, nil
	}
	i, err := strconv.ParseInt(limit, 10, 32)
	// A page holds at least one row: the lists read the last row of a full page as the next cursor.
	if err != nil || i > int64(max) || i < 1 {
		return 0, errx.PageLimit(max)
	}

	return int32(i), nil
}
