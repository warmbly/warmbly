package geo

import (
	"encoding/binary"
	"errors"
	"fmt"
	"io"
	"net/netip"
	"os"
	"strings"
	"sync"

	ip2location "github.com/ip2location/ip2location-go/v9"
	"github.com/oschwald/geoip2-golang/v2"
)

// database is one opened geolocation file, whichever format it is in.
//
// A MaxMind-format database is read with the MaxMind reader, which also covers
// the IP2Location LITE MMDB edition and DB-IP's Lite files, since both use the
// GeoLite2-City layout. An IP2Location BIN file is a different format and is
// read with the IP2Location reader.
type database interface {
	lookup(ip netip.Addr) Info
	Close() error
}

// openDatabase opens the file at location, detecting its format from the
// content rather than the name.
func openDatabase(location string) (database, error) {
	mmdb, mmdbErr := geoip2.Open(location)
	if mmdbErr == nil {
		return &maxmindDatabase{r: mmdb}, nil
	}
	binErr := checkBIN(location)
	if binErr == nil {
		var bin *ip2location.DB
		if bin, binErr = ip2location.OpenDB(location); binErr == nil {
			return &ip2locationDatabase{r: bin}, nil
		}
	}
	// Neither reader took it. When the file itself cannot be read, both fail
	// for that reason and the MaxMind reader's error says so.
	if _, statErr := os.Stat(location); statErr != nil {
		return nil, mmdbErr
	}
	return nil, fmt.Errorf("%w (and not an IP2Location BIN database: %v)", mmdbErr, binErr)
}

// binDatabaseTypes is the highest BIN edition (DB26) the reader has field tables for.
const binDatabaseTypes = 26

// checkBIN refuses a file whose header the BIN reader cannot trust: it indexes its tables by the edition unchecked.
func checkBIN(location string) error {
	f, err := os.Open(location)
	if err != nil {
		return err
	}
	defer f.Close()
	st, err := f.Stat()
	if err != nil {
		return err
	}
	var h [64]byte
	if _, err := io.ReadFull(f, h[:]); err != nil {
		return fmt.Errorf("header: %w", err)
	}
	at := func(i int) uint64 { return uint64(binary.LittleEndian.Uint32(h[i:])) }
	edition, columns, year := h[0], uint64(h[1]), h[2]
	if edition < 1 || edition > binDatabaseTypes || columns < 2 || (year >= 21 && h[29] != 1) {
		return errors.New("unknown header")
	}
	v4, v4At, v6, v6At, size := at(5), at(9), at(13), at(17), uint64(st.Size())
	if v4 == 0 && v6 == 0 {
		return errors.New("no rows")
	}
	// Row addresses count from 1; a column is 4 bytes, and an IPv6 row's first is 16.
	if (v4 > 0 && (v4At == 0 || v4At-1+v4*columns*4 > size)) || (v6 > 0 && (v6At == 0 || v6At-1+v6*(columns*4+12) > size)) {
		return errors.New("rows past the end of the file")
	}
	if year >= 21 && at(31) > size {
		return errors.New("shorter than its header says")
	}
	return nil
}

type maxmindDatabase struct {
	r *geoip2.Reader
}

func (m *maxmindDatabase) Close() error { return m.r.Close() }

func (m *maxmindDatabase) lookup(ip netip.Addr) Info {
	var info Info
	cityRecord, err := m.r.City(ip)
	if err != nil || cityRecord == nil {
		return info
	}
	info.City = cityRecord.City.Names.English
	if len(cityRecord.Subdivisions) > 0 {
		info.Region = cityRecord.Subdivisions[0].Names.English
	}
	info.Country = cityRecord.Country.Names.English
	info.CountryCode = cityRecord.Country.ISOCode
	info.PostalCode = cityRecord.Postal.Code
	// Nil coordinates mean the database has no position for this
	// address, which is different from a position at 0,0.
	if cityRecord.Location.Latitude != nil && cityRecord.Location.Longitude != nil {
		info.Latitude = *cityRecord.Location.Latitude
		info.Longitude = *cityRecord.Location.Longitude
	}
	info.AccuracyRadiusKm = cityRecord.Location.AccuracyRadius
	return info
}

type ip2locationDatabase struct {
	r *ip2location.DB
}

func (d *ip2locationDatabase) Close() error {
	d.r.Close()
	return nil
}

// lookup maps an IP2Location record onto Info. The reader reports a field it
// has no value for, or that the database does not carry, as a placeholder
// rather than an error: "-" for an address it does not know, and a sentence
// for a field outside the database's edition, for an IPv6 address in an
// IPv4-only file, or for a string that is not an address. Those become empty
// fields, which is what the MaxMind reader returns in the same cases.
func (d *ip2locationDatabase) lookup(ip netip.Addr) Info {
	var info Info
	rec, err := d.r.Get_all(ip.String())
	if err != nil {
		return info
	}
	info.City = ip2locationValue(rec.City)
	info.Region = ip2locationValue(rec.Region)
	info.CountryCode = ip2locationValue(rec.Country_short)
	// The full name is stored right after the two-letter code, so for a
	// record with no country the name is read from whatever follows the "-"
	// placeholder. No code means no country.
	if info.CountryCode != "" {
		info.Country = ip2locationValue(rec.Country_long)
	}
	info.PostalCode = ip2locationValue(rec.Zipcode)
	// Coordinates are only meaningful alongside a country. Without one the
	// record is a placeholder, and 0,0 would read as a real position.
	if info.CountryCode != "" {
		info.Latitude = float64(rec.Latitude)
		info.Longitude = float64(rec.Longitude)
	}
	return info
}

func ip2locationValue(s string) string {
	switch s {
	case "-", "Invalid IP address.", "IPv6 address missing in IPv4 BIN.":
		return ""
	}
	if strings.HasPrefix(s, unavailablePrefix) {
		return ""
	}
	return s
}

const unavailablePrefix = "This parameter is unavailable"

// Client answers location lookups from a geolocation database that may not be
// there yet.
//
// The reader is swappable because the database no longer has to be present at
// boot: a client is created immediately, answers "Unknown" while the download
// runs, and starts answering properly the moment Use hands it a reader. That is
// what keeps a slow or dead mirror from delaying a deploy's health check.
//
// Guarded by a mutex rather than an atomic pointer, deliberately. The MaxMind
// reader memory-maps its file, so closing one while a lookup is inside it is a
// segfault; holding the read lock for the whole lookup means Use cannot close
// the old reader until every in-flight lookup has left it. A read lock on an
// uncontended RWMutex costs nothing next to the lookup it guards.
type Client struct {
	mu sync.RWMutex
	r  database
}

// New opens the database at location, or returns a client with none when
// location is empty. A client with no database is fully usable; it reports
// every address as Unknown.
func New(location string) (*Client, error) {
	c := &Client{}
	if location == "" {
		return c, nil
	}
	db, err := openDatabase(location)
	if err != nil {
		return nil, err
	}
	c.r = db
	return c, nil
}

// Use points the client at the database now at location, closing whatever it
// was using. A client that had none starts answering; one that had an older
// copy picks up the newer one without a restart.
func (c *Client) Use(location string) error {
	db, err := openDatabase(location)
	if err != nil {
		return err
	}
	c.mu.Lock()
	old := c.r
	c.r = db
	c.mu.Unlock()
	if old != nil {
		_ = old.Close()
	}
	return nil
}

func (c *Client) Close() {
	if c == nil {
		return
	}
	c.mu.Lock()
	old := c.r
	c.r = nil
	c.mu.Unlock()
	if old != nil {
		_ = old.Close()
	}
}

// reader hands back the current database, or nil when there is none, together
// with the read lock's release. The caller must call the returned func.
func (c *Client) reader() (database, func()) {
	if c == nil {
		return nil, func() {}
	}
	c.mu.RLock()
	if c.r == nil {
		c.mu.RUnlock()
		return nil, func() {}
	}
	return c.r, c.mu.RUnlock
}
