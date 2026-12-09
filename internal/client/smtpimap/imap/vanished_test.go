package imap

import (
	"fmt"
	"io"
	"net"
	"strings"
	"testing"
)

type readerConn struct {
	net.Conn
	r     io.Reader
	chunk int
}

func (c *readerConn) Read(p []byte) (int, error) {
	if len(p) > c.chunk {
		p = p[:c.chunk]
	}
	return c.r.Read(p)
}

func TestVanishedFilterDropsOnlyVanishedResponses(t *testing.T) {
	body := "* VANISHED 9\r\nhello\r\n"
	cases := []struct{ name, in, want string }{
		{"after uid expunge", "* OK ready\r\n* VANISHED 301\r\nA1 OK UID EXPUNGE completed\r\n", "* OK ready\r\nA1 OK UID EXPUNGE completed\r\n"},
		{"earlier, lower case", "* vanished (EARLIER) 1:3,7\r\nA2 OK done\r\n", "A2 OK done\r\n"},
		{"inside a literal", "* 1 FETCH (BODY[] {" + fmt.Sprint(len(body)) + "}\r\n" + body + ")\r\nA3 OK\r\n", "* 1 FETCH (BODY[] {" + fmt.Sprint(len(body)) + "}\r\n" + body + ")\r\nA3 OK\r\n"},
		{"literal ends mid line", "* LIST () \"/\" {3}\r\nfoo\r\n* VANISHED 4\r\n", "* LIST () \"/\" {3}\r\nfoo\r\n"},
		{"other responses", "* 2 EXPUNGE\r\n* VANISHEDX 1\r\n+ go\r\n* SEARCH 1\r\n", "* 2 EXPUNGE\r\n* VANISHEDX 1\r\n+ go\r\n* SEARCH 1\r\n"},
		{"cut short", "* OK\r\n* VAN", "* OK\r\n* VAN"},
	}
	for _, tc := range cases {
		for _, chunk := range []int{1, 2, 5, 4096} {
			t.Run(fmt.Sprintf("%s/%d", tc.name, chunk), func(t *testing.T) {
				got, err := io.ReadAll(newVanishedFilter(&readerConn{r: strings.NewReader(tc.in), chunk: chunk}))
				if err != nil {
					t.Fatal(err)
				}
				if string(got) != tc.want {
					t.Fatalf("got %q, want %q", got, tc.want)
				}
			})
		}
	}
}
