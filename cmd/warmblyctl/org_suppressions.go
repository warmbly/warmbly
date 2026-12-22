package main

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"os"
	"strings"
	"text/tabwriter"

	"github.com/google/uuid"

	"github.com/warmbly/warmbly/internal/repository"
)

const suppressionRepairPage = 1000

// suppressionRepairTotals carries counts and entry ids only, never an address.
type suppressionRepairTotals struct {
	Organization uuid.UUID   `json:"organization_id"`
	Found        int         `json:"found"`
	Rewrite      int         `json:"rewrite"`
	Merge        int         `json:"merge"`
	Ambiguous    int         `json:"ambiguous"`
	LiftedSince  int         `json:"lifted_since"`
	Changed      int         `json:"changed_meanwhile"`
	Failed       int         `json:"failed"`
	Contacts     int64       `json:"contacts_unsubscribed"`
	Review       []uuid.UUID `json:"review_ids"`
}

func runOrgRepairSuppressions(ctx context.Context, args []string) error {
	fs := newFlagSet("org repair-suppressions")
	orgRef := fs.String("org", "", "the workspace: its id, its slug, or the owner's email")
	all := fs.Bool("all", false, "count across every workspace; cannot be combined with --apply")
	apply := fs.Bool("apply", false, "write the corrections to --org; without it nothing is written")
	limit := fs.Int("limit", 0, "correct at most this many entries in this run (0 is no limit)")
	asJSON := fs.Bool("json", false, "print the totals as JSON")
	if err := fs.Parse(args); err != nil {
		return err
	}
	if err := noExtraArgs(fs); err != nil {
		return err
	}
	*orgRef = strings.TrimSpace(*orgRef)
	switch {
	case *apply && *all:
		return errors.New("--apply takes one workspace at a time. Name it with --org.")
	case (*orgRef == "") == !*all:
		return errors.New("pass either --org <id, slug or owner email> or --all")
	case *limit < 0:
		return errors.New("--limit cannot be negative")
	}

	c, err := connect(ctx)
	if err != nil {
		return err
	}
	defer c.close()
	repo := repository.NewSuppressionRepairRepository(c.db.Pool)

	var orgs []uuid.UUID
	if *all {
		if orgs, err = repo.OrganizationsWithSuppressions(ctx); err != nil {
			return fmt.Errorf("listing workspaces: %w", err)
		}
	} else {
		id, _, err := c.resolveOrg(ctx, *orgRef)
		if err != nil {
			return err
		}
		orgs = []uuid.UUID{id}
	}

	report := []suppressionRepairTotals{}
	failed := 0
	var runErr error
	for _, org := range orgs {
		totals, err := repairSuppressions(ctx, repo, org, *apply, *limit)
		failed += totals.Failed
		if totals.Found > 0 || !*all {
			report = append(report, totals)
		}
		if err != nil {
			runErr = err
			break
		}
	}

	// What finished is committed, so an interrupted run still reports it.
	if *asJSON {
		enc := json.NewEncoder(os.Stdout)
		enc.SetIndent("", "  ")
		if err := enc.Encode(map[string]any{"applied": *apply, "complete": runErr == nil, "workspaces": report}); err != nil {
			return err
		}
	} else if err := printSuppressionRepair(report, *apply); err != nil {
		return err
	}
	if runErr != nil {
		return fmt.Errorf("stopped early: %w\nEvery entry already corrected is kept. Run it again to continue.", runErr)
	}
	if failed > 0 {
		return fmt.Errorf("%s could not be read or written. Run it again to retry.", counted(failed, "entry", "entries"))
	}
	return nil
}

func repairSuppressions(ctx context.Context, repo repository.SuppressionRepairRepository, org uuid.UUID, apply bool, limit int) (suppressionRepairTotals, error) {
	totals := suppressionRepairTotals{Organization: org, Review: []uuid.UUID{}}
	planned := map[string]bool{}
	contactsCounted := map[string]bool{}
	for after := ""; ; {
		found, next, err := repo.Candidates(ctx, org, after, suppressionRepairPage)
		if err != nil {
			return totals, err
		}
		for _, entry := range found {
			if err := ctx.Err(); err != nil {
				return totals, err
			}
			if limit > 0 && totals.Rewrite+totals.Merge >= limit {
				return totals, nil
			}
			res, err := repo.Repair(ctx, org, entry.ID, apply)
			if err != nil && ctx.Err() != nil {
				return totals, ctx.Err()
			}
			totals.Found++
			if err != nil {
				totals.Failed++
				warn("entry %s: %v", entry.ID, err)
				continue
			}
			// A dry run writes nothing, so a second entry for one address is only visible here.
			if !apply && planned[entry.Address] && res.Outcome == repository.SuppressionRepairRewrite {
				res.Outcome = repository.SuppressionRepairMerge
			}
			switch res.Outcome {
			case repository.SuppressionRepairRewrite:
				totals.Rewrite++
			case repository.SuppressionRepairMerge:
				totals.Merge++
			case repository.SuppressionRepairAmbiguous:
				totals.Ambiguous++
				totals.Review = append(totals.Review, entry.ID)
				continue
			case repository.SuppressionRepairLifted:
				totals.LiftedSince++
				totals.Review = append(totals.Review, entry.ID)
				continue
			default:
				totals.Changed++
				continue
			}
			if !apply {
				planned[entry.Address] = true
				if res.ContactsUnsubscribed > 0 {
					if contactsCounted[entry.Address] {
						res.ContactsUnsubscribed = 0
					}
					contactsCounted[entry.Address] = true
				}
			}
			totals.Contacts += res.ContactsUnsubscribed
		}
		if err := ctx.Err(); err != nil {
			return totals, err
		}
		if next == "" {
			return totals, nil
		}
		after = next
	}
}

func printSuppressionRepair(report []suppressionRepairTotals, apply bool) error {
	if !apply {
		fmt.Print("Dry run: nothing was written. Pass --org and --apply to correct one workspace.\n\n")
	}
	if len(report) == 0 {
		fmt.Println("Every active suppression entry is stored as a plain address or domain.")
		return nil
	}
	tw := tabwriter.NewWriter(os.Stdout, 0, 0, 2, ' ', 0)
	fmt.Fprintln(tw, "WORKSPACE\tFOUND\tREWRITE\tMERGE\tAMBIGUOUS\tLIFTED SINCE\tCHANGED\tFAILED\tCONTACTS OFF")
	review := false
	for _, t := range report {
		fmt.Fprintf(tw, "%s\t%d\t%d\t%d\t%d\t%d\t%d\t%d\t%d\n", t.Organization, t.Found, t.Rewrite, t.Merge, t.Ambiguous, t.LiftedSince, t.Changed, t.Failed, t.Contacts)
		review = review || len(t.Review) > 0
	}
	if err := tw.Flush(); err != nil {
		return err
	}
	if review {
		fmt.Println("\nAmbiguous and lifted entries are left as they are, for the workspace to decide. --json lists their ids.")
	}
	return nil
}
