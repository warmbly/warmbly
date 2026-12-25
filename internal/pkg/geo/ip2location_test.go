package geo

import (
	"archive/zip"
	"bytes"
	"context"
	"encoding/binary"
	"math"
	"net/http"
	"net/netip"
	"os"
	"path/filepath"
	"testing"
)

// testBIN builds a small IP2Location DB11 BIN file with two IPv4 ranges:
// 0.0.0.0 to 8.8.8.8 has no data, and 8.8.8.8 onwards is Mountain View.
//
// The layout is the published one: a 64-byte header, then 32-byte rows of an
// IP-from and seven columns, each row's end being the next row's IP-from, and
// length-prefixed strings elsewhere in the file. No index is written, so the
// reader binary-searches the rows.
func testBIN(t *testing.T) []byte {
	t.Helper()
	const headerSize, rowSize = 64, 32
	rows := 3
	dataStart := headerSize // 0-based
	stringsStart := dataStart + rows*rowSize

	var strs bytes.Buffer
	str := func(s string) uint32 {
		off := uint32(stringsStart + strs.Len())
		strs.WriteByte(byte(len(s)))
		strs.WriteString(s)
		return off
	}
	dash := str("-")
	// A country is stored as the two-letter code followed by the
	// length-prefixed full name.
	country := uint32(stringsStart + strs.Len())
	strs.WriteByte(2)
	strs.WriteString("US")
	strs.WriteByte(byte(len("United States of America")))
	strs.WriteString("United States of America")
	region := str("California")
	city := str("Mountain View")
	zip := str("94043")

	f32 := func(b *bytes.Buffer, v float32) {
		var x [4]byte
		binary.LittleEndian.PutUint32(x[:], math.Float32bits(v))
		b.Write(x[:])
	}
	u32 := func(b *bytes.Buffer, v uint32) {
		var x [4]byte
		binary.LittleEndian.PutUint32(x[:], v)
		b.Write(x[:])
	}

	var out bytes.Buffer
	header := make([]byte, headerSize)
	header[0] = 11 // DB11
	header[1] = 8  // columns
	header[2], header[3], header[4] = 26, 12, 15
	binary.LittleEndian.PutUint32(header[5:], uint32(rows))
	binary.LittleEndian.PutUint32(header[9:], uint32(dataStart+1)) // 1-based
	binary.LittleEndian.PutUint32(header[17:], 1)
	header[29] = 1 // product code, required of files dated 2021 or later
	header[30] = 1
	out.Write(header)

	ip := func(a, b, c, d uint32) uint32 { return a<<24 | b<<16 | c<<8 | d }
	row := func(from uint32, known bool) {
		u32(&out, from)
		if !known {
			u32(&out, dash)
			u32(&out, dash)
			u32(&out, dash)
			f32(&out, 0)
			f32(&out, 0)
			u32(&out, dash)
			u32(&out, dash)
			return
		}
		u32(&out, country)
		u32(&out, region)
		u32(&out, city)
		f32(&out, 37.38605)
		f32(&out, -122.08385)
		u32(&out, zip)
		u32(&out, dash)
	}
	row(0, false)
	row(ip(8, 8, 8, 8), true)
	row(ip(255, 255, 255, 255), false)
	out.Write(strs.Bytes())
	return out.Bytes()
}

func zipped(t *testing.T, files map[string][]byte) []byte {
	t.Helper()
	var buf bytes.Buffer
	zw := zip.NewWriter(&buf)
	for name, body := range files {
		w, err := zw.Create(name)
		if err != nil {
			t.Fatal(err)
		}
		if _, err := w.Write(body); err != nil {
			t.Fatal(err)
		}
	}
	if err := zw.Close(); err != nil {
		t.Fatal(err)
	}
	return buf.Bytes()
}

func writeTemp(t *testing.T, name string, body []byte) string {
	t.Helper()
	p := filepath.Join(t.TempDir(), name)
	if err := os.WriteFile(p, body, 0o644); err != nil {
		t.Fatal(err)
	}
	return p
}

func TestIP2LocationBINLookupsMapOntoInfo(t *testing.T) {
	c, err := New(writeTemp(t, "IP2LOCATION-LITE-DB11.BIN", testBIN(t)))
	if err != nil {
		t.Fatalf("New: %v", err)
	}
	defer c.Close()

	info, err := c.Lookup(netip.MustParseAddr("8.8.8.8"))
	if err != nil {
		t.Fatal(err)
	}
	want := Info{City: "Mountain View", Country: "United States of America", CountryCode: "US", Region: "California", PostalCode: "94043"}
	if info.City != want.City || info.Country != want.Country || info.CountryCode != want.CountryCode || info.Region != want.Region || info.PostalCode != want.PostalCode {
		t.Fatalf("got %+v, want %+v", *info, want)
	}
	if math.Abs(info.Latitude-37.38605) > 1e-4 || math.Abs(info.Longitude+122.08385) > 1e-4 {
		t.Fatalf("position = %v,%v", info.Latitude, info.Longitude)
	}

	// An address the database has no data for reads "-", which must not leak
	// into the labels.
	info, err = c.Lookup(netip.MustParseAddr("1.1.1.1"))
	if err != nil {
		t.Fatal(err)
	}
	if info.City != "Unknown" || info.Country != "Unknown" || info.CountryCode != "" || info.HasPosition() {
		t.Fatalf("unknown address gave %+v", *info)
	}

	// The fixture is IPv4-only, and the reader answers an IPv6 address with a
	// sentence saying so.
	info, err = c.Lookup(netip.MustParseAddr("2001:4860:4860::8888"))
	if err != nil {
		t.Fatal(err)
	}
	if info.City != "Unknown" || info.Country != "Unknown" || info.CountryCode != "" {
		t.Fatalf("IPv6 address in an IPv4 BIN gave %+v", *info)
	}
}

func TestUseSwapsBetweenDatabaseFormats(t *testing.T) {
	c, err := New(writeTemp(t, "GeoLite2-City.mmdb", testDatabase(t)))
	if err != nil {
		t.Fatal(err)
	}
	defer c.Close()
	if err := c.Use(writeTemp(t, "IP2LOCATION-LITE-DB11.BIN", testBIN(t))); err != nil {
		t.Fatalf("Use BIN after MMDB: %v", err)
	}
	info, _ := c.Lookup(netip.MustParseAddr("8.8.8.8"))
	if info.City != "Mountain View" {
		t.Fatalf("city = %q after swapping to the BIN file", info.City)
	}
}

func TestEnsureAcceptsIP2LocationZIPArchives(t *testing.T) {
	for _, tc := range []struct {
		name   string
		member string
		body   []byte
	}{
		{"BIN in ZIP", "IP2LOCATION-LITE-DB11.BIN", testBIN(t)},
		{"MMDB in ZIP", "IP2LOCATION-LITE-DB11.MMDB", testDatabase(t)},
	} {
		t.Run(tc.name, func(t *testing.T) {
			archive := zipped(t, map[string][]byte{
				"README_LITE.TXT":          []byte("readme"),
				"LICENSE-CC-BY-SA-4.0.TXT": []byte("license"),
				"._" + tc.member:           []byte("AppleDouble"),
				tc.member:                  tc.body,
			})
			dir := t.TempDir()
			path := filepath.Join(dir, "geo", "city.db")
			fetched, err := Ensure(context.Background(), path, serve(t, http.StatusOK, archive))
			if err != nil {
				t.Fatalf("Ensure: %v", err)
			}
			if !fetched {
				t.Fatal("reported nothing fetched")
			}
			got, err := os.ReadFile(path)
			if err != nil {
				t.Fatal(err)
			}
			if !bytes.Equal(got, tc.body) {
				t.Fatalf("stored %d bytes, want the %d-byte database", len(got), len(tc.body))
			}
			if _, err := New(path); err != nil {
				t.Fatalf("stored database does not open: %v", err)
			}
			left, _ := os.ReadDir(filepath.Dir(path))
			if len(left) != 1 {
				t.Fatalf("left %d files beside the database", len(left))
			}
		})
	}
}

func TestEnsureRejectsAZIPArchiveWithNoDatabase(t *testing.T) {
	dir := t.TempDir()
	path := filepath.Join(dir, "city.db")
	archive := zipped(t, map[string][]byte{"README_LITE.TXT": []byte("readme")})
	if _, err := Ensure(context.Background(), path, serve(t, http.StatusOK, archive)); err == nil {
		t.Fatal("accepted an archive with no database in it")
	}
	left, _ := os.ReadDir(dir)
	if len(left) != 0 {
		t.Fatalf("left %d file(s) behind", len(left))
	}
}

// The published databases are the real check on the fixture above. Point
// IP2LOCATION_LITE_DIR at a directory holding the extracted LITE files to run it.
func TestPublishedIP2LocationLITEFiles(t *testing.T) {
	dir := os.Getenv("IP2LOCATION_LITE_DIR")
	if dir == "" {
		t.Skip("IP2LOCATION_LITE_DIR not set")
	}
	for _, name := range []string{"IP2LOCATION-LITE-DB11.BIN", "IP2LOCATION-LITE-DB11.IPV6.BIN", "IP2LOCATION-LITE-DB11.MMDB", "IP2LOCATION-LITE-DB1.IPV6.BIN"} {
		p := filepath.Join(dir, name)
		if _, err := os.Stat(p); err != nil {
			continue
		}
		t.Run(name, func(t *testing.T) {
			c, err := New(p)
			if err != nil {
				t.Fatal(err)
			}
			defer c.Close()
			info, _ := c.Lookup(netip.MustParseAddr("8.8.8.8"))
			t.Logf("8.8.8.8: %+v", *info)
			if info.CountryCode != "US" || info.Country == "Unknown" {
				t.Fatalf("8.8.8.8 gave %+v", *info)
			}
			if name != "IP2LOCATION-LITE-DB1.IPV6.BIN" && info.City != "Mountain View" {
				t.Fatalf("8.8.8.8 city = %q", info.City)
			}
			v6, _ := c.Lookup(netip.MustParseAddr("2001:4860:4860::8888"))
			t.Logf("2001:4860:4860::8888: %+v", *v6)
			none, _ := c.Lookup(netip.MustParseAddr("203.0.113.5"))
			if none.Country != "Unknown" || none.City != "Unknown" {
				t.Fatalf("documentation address gave %+v", *none)
			}
		})
	}
	for _, z := range []string{"IP2LOCATION-LITE-DB11.BIN.ZIP", "IP2LOCATION-LITE-DB11.MMDB.ZIP"} {
		body, err := os.ReadFile(filepath.Join(dir, z))
		if err != nil {
			continue
		}
		t.Run(z, func(t *testing.T) {
			path := filepath.Join(t.TempDir(), "geo", "city.db")
			if _, err := Ensure(context.Background(), path, serve(t, http.StatusOK, body)); err != nil {
				t.Fatalf("Ensure: %v", err)
			}
			c, err := New(path)
			if err != nil {
				t.Fatal(err)
			}
			defer c.Close()
			info, _ := c.Lookup(netip.MustParseAddr("8.8.8.8"))
			if info.City != "Mountain View" {
				t.Fatalf("8.8.8.8 gave %+v", *info)
			}
		})
	}
}
