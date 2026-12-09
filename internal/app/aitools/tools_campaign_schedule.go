package aitools

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"strings"
	"time"

	"github.com/warmbly/warmbly/internal/bitmask"
	"github.com/warmbly/warmbly/internal/models"
)

// weekdayNames is the Monday-first order of the stored days bitmask (bit 0 = Monday).
var weekdayNames = []string{"monday", "tuesday", "wednesday", "thursday", "friday", "saturday", "sunday"}

const daysHelp = "Sending days, as a list of weekday names such as [\"monday\",\"friday\"] (three-letter forms like mon also work), " +
	"or the stored bitmask where bit 0 is Monday and bit 6 is Sunday (31 is Monday to Friday, 127 every day)."

// scheduleProps are update_campaign's schedule arguments.
func scheduleProps() map[string]any {
	window := objectSchema(map[string]any{
		"start": strProp("Window start, HH:MM in 24-hour time."),
		"end":   strProp("Window end, HH:MM in 24-hour time and after start; 24:00 means midnight."),
	}, "start", "end")
	days := make(map[string]any, len(weekdayNames))
	for _, d := range weekdayNames {
		days[d] = arrProp("Windows on "+d+"; leave the day out for no sending.", window)
	}
	return map[string]any{
		"timezone": strProp("IANA timezone the schedule is read in, such as Europe/Paris or America/New_York. " +
			"An empty string follows the workspace timezone; get_campaign reports the zone in use as effective_timezone."),
		"timezone_mode": enumProp("Whose clock the schedule follows: campaign (its timezone) or recipient (each lead's own, "+
			"falling back to the campaign's when a lead's is unknown).", string(models.TimezoneModeCampaign), string(models.TimezoneModeRecipient)),
		"days": map[string]any{
			"type":        []any{"array", "integer"},
			"description": daysHelp + " Days, start_time and end_time together set one window on each of those days and replace schedule_windows; one left out keeps its current value.",
			"items":       map[string]any{"type": "string"},
		},
		"start_time": strProp("Daily window start, HH:MM in 24-hour time, read in the campaign's timezone."),
		"end_time":   strProp("Daily window end, HH:MM in 24-hour time, after start_time."),
		"schedule_windows": map[string]any{
			"type": "object",
			"description": "The full weekly schedule, up to 8 windows a day, replacing the current one. Days left out do not send. " +
				"Use it for different hours per day or a lunch break; otherwise days with start_time and end_time is simpler.",
			"properties":           days,
			"additionalProperties": false,
		},
	}
}

// scheduleArgs are update_campaign's schedule arguments as the model sends them.
type scheduleArgs struct {
	Timezone        *string                        `json:"timezone"`
	TimezoneMode    *string                        `json:"timezone_mode"`
	Days            json.RawMessage                `json:"days"`
	StartTime       *string                        `json:"start_time"`
	EndTime         *string                        `json:"end_time"`
	ScheduleWindows map[string][]scheduleWindowArg `json:"schedule_windows"`
}

type scheduleWindowArg struct {
	Start string `json:"start"`
	End   string `json:"end"`
}

// apply writes the schedule arguments onto upd. Days or hours alone also
// rewrite the weekly windows, since stored windows take precedence over them.
func (a scheduleArgs) apply(ctx context.Context, d Deps, orgID, campaignID string, upd *models.UpdateCampaign) error {
	upd.Timezone = a.Timezone
	upd.TimezoneMode = a.TimezoneMode
	days, err := parseDays(a.Days)
	if err != nil {
		return err
	}
	if a.ScheduleWindows != nil {
		if days != nil || a.StartTime != nil || a.EndTime != nil {
			return errors.New("send either schedule_windows or days with start_time and end_time, not both")
		}
		w, err := parseScheduleWindows(a.ScheduleWindows)
		if err != nil {
			return err
		}
		upd.ScheduleWindows = &w
		return nil
	}
	if days == nil && a.StartTime == nil && a.EndTime == nil {
		return nil
	}
	cur, xerr := d.Campaigns.Get(ctx, orgID, campaignID)
	if xerr != nil {
		return fromErrx(xerr)
	}
	mask, start, end := cur.Days, cur.StartTime, cur.EndTime
	if days != nil {
		mask = *days
	}
	if a.StartTime != nil {
		start = *a.StartTime
	}
	if a.EndTime != nil {
		end = *a.EndTime
	}
	from, to := models.ClockMinutes(start, -1), models.ClockMinutes(end, -1)
	if from < 0 || to < 0 {
		return errors.New("start_time and end_time are HH:MM in 24-hour time, such as 09:00 and 17:30; pass both when the campaign has no daily hours yet")
	}
	if to <= from {
		return errors.New("end_time must be after start_time")
	}
	if mask == 0 {
		mask = 127 // an unset mask sends every day
	}
	var w models.ScheduleWindows
	for bit := 0; bit < 7; bit++ {
		if mask&(1<<uint(bit)) != 0 {
			w[(bit+1)%7] = []models.TimeInterval{{Start: from, End: to}}
		}
	}
	start, end = clockLabel(from), clockLabel(to)
	upd.Days, upd.StartTime, upd.EndTime, upd.ScheduleWindows = &mask, &start, &end, &w
	return nil
}

// parseDays reads days as weekday names or the Monday-first bitmask; nil when absent.
func parseDays(raw json.RawMessage) (*uint8, error) {
	if len(raw) == 0 || string(raw) == "null" {
		return nil, nil
	}
	var n int
	if json.Unmarshal(raw, &n) == nil {
		if n < 1 || n > 127 {
			return nil, errors.New("days as a number is a bitmask from 1 to 127; " + daysHelp)
		}
		mask := uint8(n)
		return &mask, nil
	}
	var names []string
	if err := json.Unmarshal(raw, &names); err != nil {
		return nil, errors.New(daysHelp)
	}
	full := make([]string, 0, len(names))
	for _, name := range names {
		day, ok := weekdayName(name)
		if !ok {
			return nil, fmt.Errorf("%q is not a weekday; %s", name, daysHelp)
		}
		full = append(full, day)
	}
	mask := bitmask.DaysToMask(full)
	if mask == 0 {
		return nil, errors.New("days needs at least one weekday")
	}
	return &mask, nil
}

// weekdayName resolves a full or three-letter weekday name to its full lowercase form.
func weekdayName(s string) (string, bool) {
	s = strings.ToLower(strings.TrimSpace(s))
	for _, d := range weekdayNames {
		if s == d || (len(s) == 3 && strings.HasPrefix(d, s)) {
			return d, true
		}
	}
	return "", false
}

// parseScheduleWindows turns weekday-keyed HH:MM windows into the stored Sunday-first form.
func parseScheduleWindows(in map[string][]scheduleWindowArg) (models.ScheduleWindows, error) {
	var w models.ScheduleWindows
	for name, windows := range in {
		day, ok := weekdayName(name)
		if !ok {
			return w, fmt.Errorf("schedule_windows key %q is not a weekday", name)
		}
		wd := weekdayIndex(day)
		for _, win := range windows {
			start, end := windowMinutes(win.Start), windowMinutes(win.End)
			if start < 0 || end < 0 {
				return w, fmt.Errorf("%s window %q to %q: times are HH:MM in 24-hour time", day, win.Start, win.End)
			}
			w[wd] = append(w[wd], models.TimeInterval{Start: start, End: end})
		}
	}
	if w.IsEmpty() {
		return w, errors.New("schedule_windows needs at least one window")
	}
	return w, nil
}

// windowMinutes reads HH:MM as minutes since midnight, with 24:00 as the end of the day; -1 when unreadable.
func windowMinutes(s string) int {
	if strings.TrimSpace(s) == "24:00" {
		return 24 * 60
	}
	return models.ClockMinutes(s, -1)
}

func weekdayIndex(day string) time.Weekday {
	for i, d := range weekdayNames {
		if d == day {
			return time.Weekday((i + 1) % 7)
		}
	}
	return time.Sunday
}

// scheduleSummary is the schedule a campaign sends on, keyed by weekday name, as HH:MM-HH:MM windows.
func scheduleSummary(c *models.Campaign) map[string][]string {
	w := c.EffectiveScheduleWindows()
	out := make(map[string][]string, 7)
	if w.IsEmpty() {
		return out
	}
	for _, day := range weekdayNames {
		for _, iv := range w[weekdayIndex(day)] {
			out[day] = append(out[day], clockLabel(iv.Start)+"-"+clockLabel(iv.End))
		}
	}
	return out
}

func clockLabel(m int) string {
	return fmt.Sprintf("%02d:%02d", m/60, m%60)
}
