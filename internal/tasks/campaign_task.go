package tasks

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"strconv"
	"strings"
	"time"

	"github.com/google/uuid"
	"github.com/rs/zerolog/log"
	"github.com/warmbly/warmbly/internal/config"
	"github.com/warmbly/warmbly/internal/errx"
	"github.com/warmbly/warmbly/internal/infrastructure/pubsub"
	"github.com/warmbly/warmbly/internal/models"
	"github.com/warmbly/warmbly/internal/observability/errs"
	"github.com/warmbly/warmbly/internal/pkg/mailhdr"
	"github.com/warmbly/warmbly/internal/pkg/mailhtml"
	"github.com/warmbly/warmbly/internal/repository"
	"github.com/warmbly/warmbly/internal/scheduler"
	"github.com/warmbly/warmbly/internal/tasks/proto"
)

func (s *tasksService) HandleCampaignTask(task *proto.ProcessTask) (result *errx.Error) {
	ctx, cancel := context.WithTimeout(context.Background(), 2*time.Minute)
	defer cancel()

	// A campaign is one self-perpetuating task, so a pass that fails must not
	// end it: the reconciler would only notice minutes later, and a failure
	// that repeats would leave every lead queued between its passes.
	claimed, handedOff := false, false
	defer func() {
		if result != nil && claimed {
			s.keepChainAfterFailure(task.TaskId, handedOff)
		}
	}()

	// STEP 1: Parse task ID
	taskID, err := uuid.Parse(task.TaskId)
	if err != nil {
		errs.CaptureException(err)
		return errx.New(errx.BadRequest, "invalid task ID")
	}

	executionKey := "campaign:" + taskID.String()
	executionStatus := "failed"
	if s.advanced != nil {
		duplicate, xerr := s.advanced.StartTaskExecution(ctx, taskID, executionKey, map[string]interface{}{
			"task_type": "campaign",
		})
		if xerr != nil {
			return xerr
		}
		if duplicate {
			return nil
		}
		defer func() {
			_ = s.advanced.CompleteTaskExecution(ctx, taskID, executionKey, executionStatus, map[string]interface{}{
				"task_type": "campaign",
			})
		}()
	}

	// STEP 2: Load task record
	taskRecord, err := s.taskRepo.GetTask(ctx, taskID)
	if err != nil {
		errs.CaptureException(err)
		return errx.InternalError()
	}

	if taskRecord == nil {
		return errx.ErrNotFound
	}

	if taskRecord.Status != "pending" {
		log.Info().
			Str("task_id", taskID.String()).
			Str("status", taskRecord.Status).
			Msg("campaign task skipped: task not in pending state")
		executionStatus = "completed"
		return nil
	}

	// STEP 3: Mark task as active (with advisory lock)
	if err := s.taskRepo.UpdateTaskStatusWithLock(ctx, taskID, "active"); err != nil {
		errs.CaptureException(err)
		return errx.InternalError()
	}
	claimed = true

	// STEP 4: Load campaign task details
	campaignTask, err := s.taskRepo.GetCampaignTask(ctx, taskID)
	if err != nil {
		errs.CaptureException(err)
		return errx.InternalError()
	}

	if campaignTask == nil {
		return errx.ErrNotFound
	}
	// campaign_tasks nulls its link when the campaign is deleted: the chain
	// ends here rather than leaving the row claimed as active.
	if campaignTask.CampaignID == nil {
		s.taskRepo.UpdateTaskStatus(ctx, taskID, "cancelled")
		executionStatus = "completed"
		return nil
	}

	// Get campaign progress for task progress events
	campaignProgress, _ := s.campaignProgressRepo.GetCampaignProgress(ctx, *campaignTask.CampaignID)
	var totalContacts, totalEmails, processedCount int
	if campaignProgress != nil {
		totalContacts = campaignProgress.TotalContacts
		totalEmails = campaignProgress.TotalContacts * campaignProgress.TotalSequences
		processedCount = campaignProgress.EmailsSent
	}

	// STEP 5: Load campaign
	campaign, err := s.campaignRepo.GetByID(ctx, *campaignTask.CampaignID)
	if err != nil {
		// Deleted between the pending check and here: the chain ends.
		if errors.Is(err, errx.ErrResourceNotFound) {
			s.taskRepo.UpdateTaskStatus(ctx, taskID, "cancelled")
			executionStatus = "completed"
			return nil
		}
		errs.CaptureException(err)
		return errx.InternalError()
	}

	// Check if campaign is still active
	if campaign.Status != "active" {
		s.taskRepo.UpdateTaskStatus(ctx, taskID, "cancelled")
		executionStatus = "completed"
		return nil // Don't create next task
	}

	// The chain woke up. Most wake-ups send nothing (the slot is not due, the
	// pool is spent, the window is closed), so this is "scheduled", never
	// "active": the dashboard read the old contact-less "active" as a send in
	// flight and showed "Sending... Unknown contact" for as long as the
	// campaign was running.
	if s.streamingPublisher != nil {
		s.streamingPublisher.PublishTaskProgress(ctx, s.sendProgress(ctx, campaign, taskID, nil, nil, "scheduled", processedCount, totalEmails, totalContacts))
	}

	// STEP 5.4: Tenancy gate. organization_id is what scopes the entitlement
	// check below and the recipient suppression check in STEP 7; missing it used
	// to skip both and send anyway. Fail closed instead — an orgless campaign is
	// stopped and surfaced, never mailed unchecked.
	if campaign.OrganizationID == nil {
		s.haltOrglessCampaign(ctx, campaign.ID, taskID)
		executionStatus = "completed"
		return nil
	}
	orgID := *campaign.OrganizationID

	// STEP 5.5: Check if organization can send campaign emails (trial expired, etc.)
	if s.featureGate != nil {
		canSend, _ := s.featureGate.CanSendCampaignEmail(ctx, orgID)
		if !canSend {
			// Organization cannot send - pause campaign
			s.campaignRepo.UpdateStatus(ctx, campaign.ID, "paused_trial_expired")
			s.taskRepo.UpdateTaskStatus(ctx, taskID, "skipped_trial_expired")
			executionStatus = "completed"
			return nil
		}

		// Check daily limit
		limit, _ := s.featureGate.GetDailyEmailLimit(ctx, orgID)
		if limit >= 0 {
			sentToday, err := s.campaignProgressRepo.CountEmailsSentTodayByOrganization(ctx, orgID)
			if err == nil && sentToday >= limit {
				s.taskRepo.UpdateTaskStatus(ctx, taskID, "skipped_daily_limit")
				if s.campaignLogRepo != nil {
					s.campaignLogRepo.CreateLog(ctx, &repository.CampaignLogEntry{
						CampaignID: campaign.ID,
						EventType:  "daily_limit_reached",
						Message:    "Campaign paused for today: organization daily email limit reached",
						Metadata: map[string]interface{}{
							"sent_today": sentToday,
							"limit":      limit,
						},
					})
				}

				// Reschedule to the next day to keep campaign progression alive.
				nextDay := time.Now().UTC().Truncate(24 * time.Hour).Add(24 * time.Hour).Add(5 * time.Minute)
				_, _, nextAccountID, calcErr := s.scheduler.CalculateNextCampaignTime(ctx, *campaignTask.CampaignID)
				if calcErr == nil || errors.Is(calcErr, scheduler.ErrCampaignDeferred) {
					if err := s.createCampaignTask(ctx, campaign.ID, nextAccountID, nextDay); err != nil {
						log.Warn().Err(err).Str("campaign_id", campaign.ID.String()).Str("task_id", taskID.String()).Msg("Failed to create next campaign task after daily limit")
					}
				}
				executionStatus = "completed"
				return nil
			}
		}
	}

	// STEP 6: Calculate next email to send
	nextTime, nextPair, accountID, err := s.scheduler.CalculateNextCampaignTime(ctx, *campaignTask.CampaignID)
	if err != nil {
		if errors.Is(err, scheduler.ErrNoEmailAccounts) {
			s.autoPauseCampaign(ctx, *campaignTask.CampaignID, taskID, autoPauseReason(err))
			executionStatus = "completed"
			return nil
		}
		if errors.Is(err, scheduler.ErrCampaignDeferred) {
			// A valid contact exists but no eligible mailbox right now (ESP-strict
			// has no same-provider mailbox, the daily new-lead cap is reached, or
			// every mailbox has spent its daily budget or is outside its hours).
			// Reschedule at the deferred slot WITHOUT sending and WITHOUT touching
			// progress / daily counters / rotation — mirrors the daily-limit path.
			// This task completes without a send, and completing it must not
			// spend the mailbox's budget either (issue #306): the budget counts
			// reserved sends, never bare wake-ups.
			// Capped: the next-due moment can be days out, and until this chain
			// wakes nothing re-reads the campaign, so leads imported meanwhile
			// would sit queued until then.
			scheduledNext := scheduler.DeferSlot(nextTime)
			if cerr := s.createCampaignTask(ctx, campaign.ID, accountID, scheduledNext); cerr != nil {
				log.Warn().Err(cerr).Str("campaign_id", campaign.ID.String()).Str("task_id", taskID.String()).Msg("Failed to schedule deferred campaign task")
			}
			s.clearIdle(ctx, campaign)
			s.taskRepo.UpdateTaskStatus(ctx, taskID, "completed")
			executionStatus = "completed"
			return nil
		}
		// Terminal: all emails sent, OR the campaign passed its end date. Both end
		// the campaign at the "completed" status (the status enum has no separate
		// "ended"); the reason differs in the activity log.
		if errors.Is(err, scheduler.ErrCampaignCompleted) || errors.Is(err, scheduler.ErrCampaignEnded) {
			reason := "Campaign completed: all emails sent"
			if errors.Is(err, scheduler.ErrCampaignEnded) {
				reason = "Campaign ended: reached its end date"
			}
			// Two counts stand between "nothing was routed" and "the campaign is
			// finished", and BOTH have to be known before it can be closed:
			// leads verification refused are never routed (issue #264), and a
			// lead held with no end reports no next-due moment because there is
			// none to wake up for (issue #470). Either would otherwise let
			// "all emails sent" close a campaign that still has work.
			//
			// A count that FAILS is not zero. Closing on a database hiccup
			// writes a claim nothing can walk back, so an unreadable count
			// leaves the campaign active and the next pass asks again.
			undeliverable, cerr := s.campaignProgressRepo.CountUndeliverableLeads(ctx, campaign.ID)
			held, herr := s.campaignProgressRepo.CountHeldLeads(ctx, campaign.ID)
			if cerr != nil || herr != nil {
				log.Warn().AnErr("undeliverable", cerr).AnErr("held", herr).
					Str("campaign_id", campaign.ID.String()).
					Msg("could not tell a finished campaign from a parked one; leaving it active for the next pass")
				if taskID != uuid.Nil {
					s.taskRepo.UpdateTaskStatus(ctx, taskID, "completed")
				}
				executionStatus = "completed"
				return nil
			}
			if undeliverable > 0 {
				if errors.Is(err, scheduler.ErrCampaignCompleted) {
					s.pauseUndeliverable(ctx, campaign.ID, taskID, undeliverable)
					executionStatus = "completed"
					return nil
				}
				reason = fmt.Sprintf("%s (%d lead(s) skipped: address verification refused them)", reason, undeliverable)
			}
			if held > 0 {
				if errors.Is(err, scheduler.ErrCampaignCompleted) {
					s.parkHeldLeads(ctx, campaign, taskID, held)
					executionStatus = "completed"
					return nil
				}
				reason = fmt.Sprintf("%s (%d lead(s) paused)", reason, held)
			}
			// A continuous campaign out of leads is waiting, not finished
			// (issue #336). Only its end date ends it.
			if errors.Is(err, scheduler.ErrCampaignCompleted) && campaign.Continuous {
				s.idleCampaign(ctx, campaign, taskID)
				executionStatus = "completed"
				return nil
			}
			if cerr := s.completeCampaign(ctx, campaign, completionReason(err)); cerr != nil {
				if errors.Is(cerr, repository.ErrCampaignSendsSettling) {
					// A step was given back moments ago; a later pass routes it.
					if terr := s.createCampaignTask(ctx, campaign.ID, taskRecord.EmailAccountID, time.Now().Add(config.CampaignTickRetrySeconds*time.Second)); terr != nil {
						log.Warn().Err(terr).Str("campaign_id", campaign.ID.String()).Msg("could not schedule the pass after a refused completion")
					}
					s.taskRepo.UpdateTaskStatus(ctx, taskID, "completed")
					executionStatus = "completed"
					return nil
				}
				log.Warn().Err(cerr).Str("campaign_id", campaign.ID.String()).Msg("Failed to mark campaign completed")
			}
			if s.campaignLogRepo != nil {
				s.campaignLogRepo.CreateLog(ctx, &repository.CampaignLogEntry{
					CampaignID: campaign.ID,
					EventType:  "completed",
					Message:    reason,
				})
			}
			// Broadcast live so the dashboard (and the sidebar campaign counters)
			// flip from "sending" to "finished" without a manual refresh.
			if s.streamingPublisher != nil {
				s.streamingPublisher.PublishCampaignEvent(ctx, &pubsub.CampaignEvent{
					BaseEvent: pubsub.BaseEvent{
						EventType: pubsub.EventCampaignCompleted,
						UserID:    campaign.UserID,
					},
					OrgID:      campaignOrgID(campaign),
					CampaignID: campaign.ID.String(),
					Name:       campaign.Name,
					Status:     "completed",
				})
			}
			s.taskRepo.UpdateTaskStatus(ctx, taskID, "completed")
			executionStatus = "completed"
			return nil
		}
		// Benign: the campaign was paused/deleted between ticks. Stop this chain
		// cleanly; a resume re-seeds it.
		if errors.Is(err, scheduler.ErrCampaignNotActive) {
			s.taskRepo.UpdateTaskStatus(ctx, taskID, "cancelled")
			executionStatus = "completed"
			return nil
		}
		// Transient / unknown error (a DB blip bubbled up from the scheduler). Do
		// NOT silently mark the task completed — that strands the campaign with no
		// successor. Record the failure for dashboard review, reset the task to
		// pending, and return 5xx so Cloud Tasks retries (with backoff). The
		// campaign reconciler is the backstop if retries are ever exhausted.
		errs.CaptureException(err)
		s.recordSchedulerFailure(ctx, campaign.ID, "scheduler_error", "Could not compute the next step; retrying", err)
		// Pulse the dashboard so the failure appears live for the whole team. A
		// CAMPAIGN_UPDATED with empty status invalidates the campaign logs query
		// without flipping the campaign's status.
		if s.streamingPublisher != nil {
			s.streamingPublisher.PublishCampaignEvent(ctx, &pubsub.CampaignEvent{
				BaseEvent:  pubsub.BaseEvent{EventType: pubsub.EventCampaignUpdated, UserID: campaign.UserID},
				OrgID:      campaignOrgID(campaign),
				CampaignID: campaign.ID.String(),
			})
		}
		s.retryCampaignTickLater(ctx, taskRecord)
		executionStatus = "failed"
		return errx.InternalError()
	}

	s.clearIdle(ctx, campaign)

	// STEP 7: Load contact and sequence
	contact, xerr := s.contactRepo.GetByID(ctx, nextPair.ContactID)
	if xerr != nil {
		return xerr
	}

	// A contact with no address has nothing for the address gates to read; their email steps are skipped below.
	emailless := strings.TrimSpace(contact.Email) == ""

	if s.advanced != nil && !emailless {
		suppressed, reason, sxerr := s.advanced.ShouldSuppressRecipient(ctx, orgID, contact.Email)
		if sxerr != nil {
			return sxerr
		}
		if suppressed {
			_ = s.taskRepo.UpdateTaskStatusWithLock(ctx, taskID, "skipped_suppressed")
			if s.campaignLogRepo != nil {
				_ = s.campaignLogRepo.CreateLog(ctx, &repository.CampaignLogEntry{
					CampaignID: campaign.ID,
					EventType:  "suppressed",
					Message:    fmt.Sprintf("Suppressed recipient skipped: %s", contact.Email),
					Metadata: map[string]interface{}{
						"reason": reason,
					},
				})
			}
			_ = s.createCampaignTask(ctx, campaign.ID, accountID, nextTime)
			executionStatus = "completed"
			return nil
		}
	}

	// Per-lead hold gate, and a backstop rather than the main defence: routing
	// already excludes held leads, but a pause (or an out-of-office reply) can
	// land between that read and this dispatch, and a hold the send raced is
	// the one thing this feature exists to stop. Re-read where it is committed,
	// alongside suppression and verification.
	hold, herr := s.campaignProgressRepo.GetLeadHold(ctx, campaign.ID, contact.ID)
	if errors.Is(herr, repository.ErrLeadNotInCampaign) {
		// Removed from the campaign between routing and here. Not an error and
		// not a hold: there is simply nobody to send to, so skip it the way the
		// other pre-send gates do and let the chain carry on.
		_ = s.taskRepo.UpdateTaskStatusWithLock(ctx, taskID, "skipped_suppressed")
		_ = s.createCampaignTask(ctx, campaign.ID, accountID, nextTime)
		executionStatus = "completed"
		return nil
	}
	if herr != nil {
		// Fail closed: an unreadable hold is not an absent one, and sending to
		// somebody who asked not to be is the failure this gate exists for.
		errs.CaptureException(herr)
		s.taskRepo.RecordTaskFailure(ctx, taskID, "Could not read the lead's hold", herr.Error())
		s.retryCampaignTickLater(ctx, taskRecord)
		executionStatus = "failed"
		return errx.InternalError()
	}
	if hold != nil {
		_ = s.taskRepo.UpdateTaskStatusWithLock(ctx, taskID, "skipped_paused")
		if s.campaignLogRepo != nil {
			_ = s.campaignLogRepo.CreateLog(ctx, &repository.CampaignLogEntry{
				CampaignID: campaign.ID,
				EventType:  "paused_lead",
				Message:    fmt.Sprintf("Paused lead skipped: %s", contactLabel(contact)),
				Metadata:   map[string]interface{}{"reason": hold.Reason, "source": hold.Source},
			})
		}
		_ = s.createCampaignTask(ctx, campaign.ID, accountID, nextTime)
		executionStatus = "completed"
		return nil
	}

	// Pre-send verification gate: drop addresses already known to be invalid
	// (bad syntax / no MX / 550 RCPT) before a worker sends and earns a hard
	// bounce. 'invalid' is always dropped; 'risky' is dropped only when the
	// campaign's "send to risky emails" toggle is off (see the next gate).
	// 'unknown'/'valid' always send.
	if !emailless && contact.VerificationStatus == "invalid" {
		_ = s.taskRepo.UpdateTaskStatusWithLock(ctx, taskID, "skipped_suppressed")
		if s.campaignLogRepo != nil {
			_ = s.campaignLogRepo.CreateLog(ctx, &repository.CampaignLogEntry{
				CampaignID: campaign.ID,
				EventType:  "suppressed",
				Message:    fmt.Sprintf("Unverifiable recipient skipped: %s", contact.Email),
				Metadata:   map[string]interface{}{"reason": contact.VerificationReason},
			})
		}
		_ = s.createCampaignTask(ctx, campaign.ID, accountID, nextTime)
		executionStatus = "completed"
		return nil
	}

	// Risky-recipient gate: when "send to risky emails" is off, also drop
	// addresses verification flagged 'risky' (catch-all / role / low-quality),
	// which raise bounce risk. Enforces the campaign.RiskyEmails toggle that the
	// settings UI exposes — without this the toggle is stored but inert.
	if !emailless && !campaign.RiskyEmails && contact.VerificationStatus == "risky" {
		_ = s.taskRepo.UpdateTaskStatusWithLock(ctx, taskID, "skipped_suppressed")
		if s.campaignLogRepo != nil {
			_ = s.campaignLogRepo.CreateLog(ctx, &repository.CampaignLogEntry{
				CampaignID: campaign.ID,
				EventType:  "suppressed",
				Message:    fmt.Sprintf("Risky recipient skipped (send to risky emails is off): %s", contact.Email),
				Metadata:   map[string]interface{}{"reason": contact.VerificationReason},
			})
		}
		_ = s.createCampaignTask(ctx, campaign.ID, accountID, nextTime)
		executionStatus = "completed"
		return nil
	}

	sequence, err := s.campaignRepo.GetSequenceByID(ctx, nextPair.SequenceID)
	if err != nil {
		errs.CaptureException(err)
		return errx.InternalError()
	}

	// STEP 7.6: Non-email nodes (action / wait). These run a control-plane side
	// effect and route onward WITHOUT sending mail — the render/send block below
	// is reached only for email nodes. We stamp the node visited so routing
	// advances past it next tick, then schedule the next campaign tick (now for
	// instant actions and "end", now+wait for a wait node). An "end" node has no
	// outgoing connection, so the contact drops out of routing afterwards while
	// the campaign keeps processing other contacts.
	if sequence.Kind != "email" {
		// Routing continues from the latest stamped step, so a node stamped while
		// the email before it is unconfirmed would strand that email if it is given back.
		if s.holdForThreadParent(ctx, campaign, contact, sequence, taskID, accountID, nextTime) {
			executionStatus = "completed"
			return nil
		}
		var cfg models.ActionConfig
		if len(sequence.Action) > 0 {
			_ = json.Unmarshal(sequence.Action, &cfg)
		}
		if cfg.Type == models.ActionSocial {
			s.runSocialStep(ctx, campaign, contact, sequence, &cfg, taskID, accountID, nextTime)
			executionStatus = "completed"
			return nil
		}
		aerr := s.executeActionNode(ctx, campaign, contact, sequence.ID, &cfg)
		if errors.Is(aerr, errUnknownAction) {
			s.holdUnknownStep(ctx, campaign, contact, sequence.ID, cfg.Type, taskID, accountID, nextTime)
			executionStatus = "completed"
			return nil
		}
		if aerr != nil {
			log.Warn().Err(aerr).Str("campaign_id", campaign.ID.String()).Str("task_id", taskID.String()).Str("action", cfg.Type).Msg("Action node execution failed")
		}
		resumeAt := nextTime
		if cfg.Type == "wait" && cfg.WaitMinutes != nil && *cfg.WaitMinutes > 0 {
			resumeAt = time.Now().UTC().Add(time.Duration(*cfg.WaitMinutes) * time.Minute)
		}
		if rerr := s.campaignProgressRepo.RecordEmailSent(ctx, campaign.ID, contact.ID, sequence.ID); rerr != nil {
			log.Warn().Err(rerr).Str("campaign_id", campaign.ID.String()).Msg("Failed to record action node progress")
		}
		if cerr := s.createCampaignTask(ctx, campaign.ID, accountID, resumeAt); cerr != nil {
			log.Warn().Err(cerr).Str("campaign_id", campaign.ID.String()).Msg("Failed to schedule next task after action node")
		}
		if s.campaignLogRepo != nil {
			// Record the real outcome: a failed or skipped action (e.g. the linked
			// automation is disabled) must be visible, not logged as if it ran.
			evt, msg := "action", fmt.Sprintf("Ran '%s' action for %s", cfg.Type, contact.Email)
			if aerr != nil {
				evt, msg = "action_skipped", fmt.Sprintf("Action '%s' for %s did not run: %v", cfg.Type, contact.Email, aerr)
			}
			_ = s.campaignLogRepo.CreateLog(ctx, &repository.CampaignLogEntry{
				CampaignID: campaign.ID,
				EventType:  evt,
				Message:    msg,
			})
		}
		s.taskRepo.UpdateTaskStatus(ctx, taskID, "completed")
		executionStatus = "completed"
		return nil
	}

	if emailless {
		s.skipEmaillessStep(ctx, campaign, contact, sequence, taskID, accountID, nextTime)
		executionStatus = "completed"
		return nil
	}

	// A reply in the lead's thread waits for the email it answers, so it never
	// reaches them as a new conversation ahead of that email.
	if sequence.ThreadReply && s.holdForThreadParent(ctx, campaign, contact, sequence, taskID, accountID, nextTime) {
		executionStatus = "completed"
		return nil
	}

	// STEP 7.4: Load the sending mailbox and take it for this send. Campaigns
	// sharing a pool read it independently, so two passes can pick the same
	// mailbox in the same moment; only one claim wins its gap (issue #942).
	account, xerr := s.emailRepo.GetByID(ctx, accountID)
	if xerr != nil {
		return xerr
	}
	if claimer, ok := s.scheduler.(scheduler.SendClaimer); ok {
		claimed, cerr := claimer.ClaimSend(ctx, account)
		if cerr != nil {
			errs.CaptureException(cerr)
			s.taskRepo.RecordTaskFailure(ctx, taskID, "Could not take the mailbox for the send", cerr.Error())
			s.retryCampaignTickLater(ctx, taskRecord)
			executionStatus = "failed"
			return errx.InternalError()
		}
		if !claimed {
			// Nothing is reserved yet. The next pass sees the claim, so it
			// picks a clear mailbox or waits out this one's gap.
			if terr := s.createCampaignTask(ctx, campaign.ID, account.ID, scheduler.ClaimRetrySlot()); terr != nil {
				log.Warn().Err(terr).Str("campaign_id", campaign.ID.String()).Str("task_id", taskID.String()).Msg("Failed to schedule the campaign's next pass after losing its mailbox to another campaign")
			}
			s.taskRepo.UpdateTaskStatus(ctx, taskID, "completed")
			executionStatus = "completed"
			return nil
		}
	}

	// Load this step's attachments (campaign-wide files plus the step's own;
	// metadata only — the worker fetches the bytes from object storage by S3
	// key at send time).
	attachmentRefs := s.campaignAttachmentRefs(ctx, campaign.ID, sequence.ID)

	// STEP 7.5: Update campaign task with contact_id and sequence_id for tracking
	// This allows the tracking consumer to find the correct contact/sequence when
	// processing open/click events from the tracking pixel service
	if err := s.taskRepo.UpdateCampaignTaskTracking(ctx, taskID, contact.ID, sequence.ID); err != nil {
		errs.CaptureException(err)
		s.retryCampaignTickLater(ctx, taskRecord)
		executionStatus = "failed"
		return errx.InternalError()
	}

	// stop_on_reply and stop_on_meeting are enforced inside FindRoutedPairs (STEP 6), and are
	// ROUTE-AWARE: a contact who replied is only handed back when their next step
	// is part of the reply flow (the reply branch's own path). The normal cold
	// sequence stops there, so there is no longer a blanket "contact has replied,
	// skip" check here — that would also kill the reply branch's follow-up emails.

	// STEP 9.25: Stamp the mailbox this send actually goes out from. The chain
	// seeds a task with the previous tick's pick, and rotation chooses again
	// here, so tasks.email_account_id (today's budget, the min-gap clock,
	// rotation's own position, bounce and complaint rates, the contact's
	// activity feed) has to be corrected before the send (issue #392). Failing
	// it fails the task like the reservation: a send charged to another mailbox
	// would let this one past its daily cap.
	if account.ID != taskRecord.EmailAccountID {
		if err := s.taskRepo.UpdateTaskEmailAccount(ctx, taskID, account.ID); err != nil {
			errs.CaptureException(err)
			s.taskRepo.RecordTaskFailure(ctx, taskID, "Could not record the sending mailbox", err.Error())
			s.recordSchedulerFailure(ctx, campaign.ID, "sender_attribution_failed",
				fmt.Sprintf("Could not record which mailbox is sending to %s; retrying", contact.Email), err)
			s.retryCampaignTickLater(ctx, taskRecord)
			executionStatus = "failed"
			return errx.InternalError()
		}
		taskRecord.EmailAccountID = account.ID
	}

	// The Reply-To this send is about to carry is the evidence that credits a
	// reply landing in another workspace mailbox, so it is on the row before
	// the mail can be answered, and a send that cannot record it waits. It is
	// written on every attempt: a retry reuses the row and may send without one.
	if err := s.taskRepo.UpdateTaskReplyTo(ctx, taskID, account.ReplyToHeader()); err != nil {
		errs.CaptureException(err)
		s.taskRepo.RecordTaskFailure(ctx, taskID, "Could not record the reply-to address", err.Error())
		s.recordSchedulerFailure(ctx, campaign.ID, "reply_to_record_failed",
			fmt.Sprintf("Could not record where %s's reply should land; retrying", contact.Email), err)
		s.retryCampaignTickLater(ctx, taskRecord)
		executionStatus = "failed"
		return errx.InternalError()
	}

	// Who else the email copies, read for an email step before the send is
	// reserved. Fail closed: copies that cannot be checked against suppression
	// are not sent, and neither is the email without the copies chosen.
	copyCC, copyBCC, cerr := s.campaignCopies(ctx, orgID, campaign, contact)
	if cerr != nil {
		errs.CaptureException(cerr)
		s.taskRepo.RecordTaskFailure(ctx, taskID, "Could not read who the email copies", cerr.Error())
		s.retryCampaignTickLater(ctx, taskRecord)
		executionStatus = "failed"
		return errx.InternalError()
	}

	// STEP 9.4: The conversation this step joins. A follow-up is a nudge on the
	// email the contact already has, not a second cold email, so every step
	// after their first is threaded onto the last one they received: the
	// parent's Message-ID becomes In-Reply-To/References, which is what the
	// RECIPIENT's client threads on, and the parent's provider thread handle
	// files it in the same conversation in the SENDER's mailbox (issue #472).
	// A contact's first email has no parent and opens the thread.
	threadParent := s.threadParent(ctx, campaign.ID, contact.ID, sequence)

	// STEP 9.5: Resolve {{form_link:...}} markers to per-recipient form URLs
	// BEFORE templating, so the substituted literal survives the naive
	// fallback and gets wrapped by click tracking in STEP 11 like any link.
	rawSubject, rawBodyHTML, rawBodyPlain := sequence.Subject, sequence.BodyHTML, sequence.BodyPlain
	// A reply carries the conversation's subject, so a threading step does not
	// have one of its own: it inherits it here, before rendering, so the merge
	// fields resolve for THIS contact. Empty means the step writes its own.
	threadSubject := s.threadSubject(ctx, campaign.ID, sequence, threadParent)
	if threadSubject != "" {
		rawSubject = threadSubject
	}
	// A lead's own copy of the step replaces it, A/B variants included. Fail
	// closed: sending the shared copy to a lead someone personalized for is wrong.
	override, oerr := s.leadOverride(ctx, campaign.ID, contact.ID, sequence.ID)
	if oerr != nil {
		errs.CaptureException(oerr)
		s.taskRepo.RecordTaskFailure(ctx, taskID, "Could not read the lead's own copy of this step", oerr.Error())
		s.retryCampaignTickLater(ctx, taskRecord)
		executionStatus = "failed"
		return errx.InternalError()
	}
	if override != nil {
		rawBodyHTML, rawBodyPlain = override.BodyHTML, override.BodyPlain
		if threadSubject == "" {
			rawSubject = override.Subject
		}
	}
	s.resolveFormLinks(ctx, orgID, campaign, contact, &rawSubject, &rawBodyHTML, &rawBodyPlain)

	// STEP 9.75: The recipient's opt-out. The link (when the instance can
	// mint one) backs the List-Unsubscribe header, the link-mode footer and
	// any {{.UnsubscribeLink}} the step places by hand; the footer mode comes
	// from Settings > Sending unless the campaign overrides it.
	optOut := s.resolveOptOut(ctx, orgID, campaign)
	var unsubscribeURL string
	if s.unsubLinks != nil && s.unsubLinks.Enabled() {
		// On the workspace's own verified tracking domain when it has one, so
		// the opt-out address sits on the sender's domain like every other link
		// in the email rather than naming the platform.
		unsubscribeURL = s.mintUnsubscribeLink(ctx, resolveOptOutOrigin(account, campaign), orgID, campaign.ID, contact.ID)
	}
	extra := templateContext(account, unsubscribeURL)

	stepIndex := sequence.Position
	if stepIndex < 1 {
		stepIndex = 1
	}
	// Review mode must not draw a live A/B arm for copy the reviewer will
	// replace, so resolve it before the picker below.
	reviewActive := false
	if s.controlPlane != nil {
		active, xerr := s.controlPlane.ReviewActive(ctx, orgID, campaign.ID, stepIndex)
		if xerr != nil {
			s.retryCampaignTickLater(ctx, taskRecord)
			return xerr
		}
		reviewActive = active
	}
	park := func(reason string) *errx.Error {
		if s.campaignLogRepo != nil {
			_, _ = s.campaignLogRepo.CreateLogOnce(ctx, &repository.CampaignLogEntry{
				CampaignID: campaign.ID,
				EventType:  "send_blocked_review",
				Message:    fmt.Sprintf("Held %s: awaiting review approval for step %d", contact.Email, stepIndex),
				Metadata: map[string]interface{}{
					"contact_id": contact.ID.String(), "sequence_id": sequence.ID.String(), "reason": reason,
				},
			}, "contact_id", contact.ID.String(), time.Now().Add(-time.Hour))
		}
		_ = s.taskRepo.UpdateTaskStatusWithLock(ctx, taskID, "skipped_unapproved")
		delay := 15 * time.Minute
		if reason == "materialized" {
			// The lead is now held, so the next tick reviews the next lead
			// instead of re-picking this one.
			delay = 30 * time.Second
		}
		_ = s.createCampaignTask(ctx, campaign.ID, accountID, time.Now().Add(delay))
		return nil
	}

	// STEP 10: Pick the copy, then render it with contact variables exactly
	// once and expand any {a|b|c} spintax per-recipient. Rendering happens after
	// the variant pick so a contact value is never parsed as template text.
	resolveLinks := func(parts ...*string) { s.resolveFormLinks(ctx, orgID, campaign, contact, parts...) }
	var picker variantSelector
	if s.advanced != nil && override == nil && !reviewActive {
		picker = s.advanced
	}
	rendered, sxerr := selectAndRender(ctx, picker, orgID, campaign.ID, sequence.ID, *contact, extra, threadSubject, rawSubject, rawBodyHTML, rawBodyPlain, resolveLinks)
	if sxerr != nil {
		return sxerr
	}
	subject, bodyHTML, bodyPlain := rendered.Subject, rendered.BodyHTML, rendered.BodyPlain
	// A recorded conversation subject is already rendered: reuse it verbatim.
	if threadParent != nil && threadParent.SubjectSent && threadSubject != "" {
		subject = threadSubject
	}

	// STEP 10.4: The control-plane release gate. Review mode sends the approved
	// revision's content; a pair without one is parked rather than rendered
	// from the sequence.
	reviewed := false
	materialize := false
	shadowMode := false
	var releaseDecision *models.ControlPlaneReleaseDecision
	if s.controlPlane != nil {
		decision, cerr := s.controlPlane.ReleaseDecision(ctx, orgID, campaign.ID, contact.ID, sequence.ID, stepIndex)
		if cerr != nil {
			s.retryCampaignTickLater(ctx, taskRecord)
			return cerr
		}
		if !decision.Approved {
			if (decision.Reason == "no_review_draft" || decision.Reason == "delivery_binding_required") && (reviewActive || decision.Shadow) {
				// This is the first due tick for the pair: let the copy resolve
				// below, bind the live delivery settings, then hold it for review.
				materialize = true
				shadowMode = decision.Shadow
			} else {
				return park(decision.Reason)
			}
		}
		if decision.Revision != nil {
			if decision.Revision.SenderAccountID != nil && *decision.Revision.SenderAccountID != account.ID {
				materialize = true
			}
			if decision.Revision.RecipientEmail != contact.Email {
				materialize = true
			}
			if frozen, _ := decision.Revision.RenderContext["delivery_hash"].(string); frozen != "" {
				parentID := ""
				if threadParent != nil {
					parentID = threadParent.MessageID
				}
				live := deliveryHash(deliveryConfig(account, campaign, optOut, attachmentRefs, copyCC, copyBCC, sequence, parentID, optOut.Mode != models.UnsubscribeModeOff))
				if frozen != live {
					materialize = true
				}
			}
			subject = decision.Revision.Subject
			bodyPlain = decision.Revision.BodyText
			bodyHTML = ""
			if decision.Revision.BodyHTML != nil {
				bodyHTML = *decision.Revision.BodyHTML
			}
			reviewed = !materialize
			if reviewed {
				decisionCopy := *decision
				releaseDecision = &decisionCopy
			}
		}
	}

	// STEP 10.5: Resolve per-recipient AI variables (AI blocks in the body that
	// generate unique copy for THIS contact). Runs before tracking/signature so
	// the generated copy gets open/click tracking like any other body text. A
	// zero-cost no-op when the body has no AI blocks. A generation failure fails
	// the send (recorded like other send failures) so the task retries with the
	// same cached output.
	var usedAI map[string]string
	if !reviewed && s.aiProvider != nil && s.aiCredits != nil {
		var aerr error
		subject, bodyHTML, bodyPlain, usedAI, aerr = s.resolveAIVariablesWith(ctx, campaign, contact, sequence.ID, subject, bodyHTML, bodyPlain, aiVarWrite{})
		if aerr != nil {
			s.taskRepo.RecordTaskFailure(ctx, taskID, "AI variable resolution failed", aerr.Error())
			if s.campaignLogRepo != nil {
				s.campaignLogRepo.CreateLog(ctx, &repository.CampaignLogEntry{
					CampaignID: campaign.ID,
					EventType:  "email_failed",
					Message:    fmt.Sprintf("Failed to resolve AI variables for %s", contact.Email),
					Metadata: map[string]interface{}{
						"contact_id":  contact.ID.String(),
						"sequence_id": sequence.ID.String(),
						"error":       aerr.Error(),
					},
				})
			}
			s.retryCampaignTickLater(ctx, taskRecord)
			executionStatus = "failed"
			return errx.InternalError()
		}
	}

	// Follow-ups thread on exactly this subject; a failed write falls back to the step's.
	if err := s.taskRepo.UpdateCampaignTaskSubject(ctx, taskID, subject); err != nil {
		log.Warn().Err(err).Str("campaign_id", campaign.ID.String()).Str("task_id", taskID.String()).
			Msg("Could not record the subject this send carries")
	}

	// STEP 10.6: A plain-text campaign ships no HTML part at all. Tracking
	// below only rewrites HTML, so dropping it here is what makes the
	// setting's "disables tracking" promise true.
	if campaign.TextOnly {
		if bodyPlain == "" && bodyHTML != "" {
			bodyPlain = ExtractPlainTextFromHTML(bodyHTML)
		}
		bodyHTML = ""
	}

	// A blank HTML alternative never ships as the part the client prefers.
	// Shared with the preview and the test send (see dropBlankHTMLPart).
	bodyHTML = dropBlankHTMLPart(bodyHTML, bodyPlain)

	// STEP 10.7: A hand-placed {{.UnsubscribeLink}} resolved to the bare signed
	// URL; give it an anchor so the recipient reads "Unsubscribe" and not the
	// API address (issue #341). After the plain part was derived, so plain text
	// keeps the URL it needs, and before tracking, which leaves it alone.
	bodyHTML = linkifyUnsubscribeURL(bodyHTML, unsubscribeURL, optOut.LinkText)

	if materialize {
		if bodyPlain == "" && bodyHTML != "" {
			bodyPlain = ExtractPlainTextFromHTML(bodyHTML)
		}
		contactID := contact.ID
		sequenceID := sequence.ID
		footerProvided := optOut.Mode != models.UnsubscribeModeOff
		parentID := ""
		if threadParent != nil {
			parentID = threadParent.MessageID
		}
		delivery := deliveryConfig(account, campaign, optOut, attachmentRefs, copyCC, copyBCC, sequence, parentID, footerProvided)
		if _, xerr := s.controlPlane.Materialize(ctx, orgID, nil, &models.ControlPlaneDraftInput{
			CampaignID: campaign.ID, ContactID: &contactID, SequenceID: &sequenceID,
			StepIndex: stepIndex, SenderAccountID: &account.ID,
			FromName: account.Name, ReplyTo: account.ReplyToHeader(),
			Subject: subject, BodyText: bodyPlain, BodyHTML: bodyHTML,
			RenderContext: map[string]any{
				"materialized": "send_path", "sequence_id": sequence.ID.String(),
				"text_only": campaign.TextOnly, "sender_email": account.Email,
				"delivery": delivery, "delivery_hash": deliveryHash(delivery),
			},
		}, footerProvided); xerr != nil {
			s.taskRepo.RecordTaskFailure(ctx, taskID, "Could not freeze the reviewed copy", xerr.Error())
			s.retryCampaignTickLater(ctx, taskRecord)
			return xerr
		}
		if shadowMode {
			// Shadow mode keeps the evaluated draft and sends the normal copy.
		} else {
			return park("materialized")
		}
	}

	// STEP 10.75: Score the copy the recipient will actually receive, after
	// merge fields, spintax, A/B and AI blocks have resolved. Advisory: it
	// warns once per step and never blocks or delays the send.
	s.warnOnWeakContent(ctx, orgID, campaign.ID, sequence.ID, sequence.Position+1,
		subject, bodyHTML, bodyPlain, len(attachmentRefs))

	// STEP 10.9: Add the signature before tracking, so its links are tracked
	// and tagged like the body's and the open pixel sits under it.
	if account.SignatureSync {
		if bodyHTML != "" {
			bodyHTML = AddSignature(bodyHTML, account.SignatureHTML, true)
		}
		if bodyPlain != "" {
			bodyPlain = AddSignature(bodyPlain, account.SignaturePlain, false)
		}
	}

	// STEP 11: Add tracking on the host resolveTrackingHost picks, and log any
	// override that was configured but not verified so a customer whose links
	// are not going through their own domain can see why.
	trackingDomain, ignored := resolveTrackingHost(config.TrackingHost(), account, campaign)
	if s.campaignLogRepo != nil {
		for _, ign := range ignored {
			s.campaignLogRepo.CreateLog(ctx, &repository.CampaignLogEntry{
				CampaignID: campaign.ID,
				EventType:  "tracking_domain_unverified",
				Message:    ign.Message,
				Metadata:   map[string]interface{}{"scope": ign.Scope, "tracking_domain": ign.Domain, "mailbox": account.Email},
			})
		}
	}

	var sendTracking models.SendTracking
	if campaign.OpenTracking && bodyHTML != "" {
		bodyHTML = AddOpenTrackingPixel(bodyHTML, taskID, trackingDomain)
		sendTracking.Opens = true
	}

	if bodyHTML != "" && (campaign.LinkTracking || campaign.UTMTracking) {
		linkOpts := LinkTracking{
			TaskID:         taskID,
			CampaignID:     campaign.ID,
			TrackingDomain: trackingDomain,
			Wrap:           campaign.LinkTracking,
			UTM:            CampaignUTM(campaign),
		}
		tracked, links := TrackLinks(bodyHTML, linkOpts)
		if len(links) == 0 {
			bodyHTML = tracked
		} else if err := s.trackedLinkRepo.CreateBatch(ctx, links); err != nil {
			// Tracking is a nicety: ship the original working links rather
			// than tickets that would 404 at the tracking service. UTM tags
			// need no ticket, so they still go on.
			log.Warn().Err(err).Str("campaign_id", campaign.ID.String()).Str("task_id", taskID.String()).Msg("Failed to store tracked links; sending untracked")
			bodyHTML, _ = TrackLinks(bodyHTML, LinkTracking{TrackingDomain: linkOpts.TrackingDomain, UTM: linkOpts.UTM})
		} else {
			bodyHTML = tracked
			sendTracking.Clicks = campaign.LinkTracking
		}
	}
	if campaign.UTMTracking && bodyPlain != "" {
		bodyPlain = TagPlainTextLinks(bodyPlain, CampaignUTM(campaign), trackingDomain)
	}

	// STEP 12.5: Opt-out footer, after click tracking so the link is never
	// rewritten into a tracked ticket.
	bodyHTML, bodyPlain = appendOptOut(bodyHTML, bodyPlain, optOut, unsubscribeURL)

	// STEP 12.75: Copy any embedded stylesheet onto the elements it matches.
	// Outlook.com, Yahoo and Gmail's mobile clients drop <style> blocks, so a
	// design written with classes arrives unstyled without this. Last, so the
	// signature and footer are inlined with the body; a no-op for a body with
	// no <style>, which is every campaign written in the visual editor.
	bodyHTML = mailhtml.InlineCSS(bodyHTML)

	// STEP 13: Warm the organization DEK so the publisher's encrypt pass (the
	// one whose ciphertext is actually sent) fails fast here if KMS is down.
	if account.OrganizationID == nil {
		errs.CaptureException(fmt.Errorf("email account %s has no organization", account.ID))
		return errx.InternalError()
	}
	if _, err := s.cipherService.Cipher(ctx, *account.OrganizationID); err != nil {
		errs.CaptureException(err)
		return errx.InternalError()
	}

	// STEP 14: Generate Message-ID, on the domain the message is actually
	// From, which is the send-as alias when the mailbox has one.
	messageID := generateMessageID(account.SendFrom())

	// STEP 15: Build tracking info (worker receives the already-resolved host).
	// A plain-text send carries none: there is no HTML for a pixel or a
	// wrapped link to live in.
	var tracking *models.TrackingInfo
	if !campaign.TextOnly && (campaign.OpenTracking || campaign.LinkTracking) {
		tracking = &models.TrackingInfo{
			OpenTracking:   campaign.OpenTracking,
			LinkTracking:   campaign.LinkTracking,
			TrackingDomain: trackingDomain,
		}
	}

	// STEP 15.5: The List-Unsubscribe header carries the same signed link.
	// Off when the campaign disabled it, or when no link could be minted: a
	// header pointing nowhere is worse than none.
	headerURL := ""
	if campaign.UnsubscribeHeader {
		headerURL = unsubscribeURL
	}

	// STEP 15.9: Reserve the send BEFORE it goes on the bus. Once the command is
	// published the recipient's copy is committed, so the record of the attempt
	// has to exist first: without it, a crash or a failed progress write between
	// the dispatch and the sent_at stamp leaves the step looking "never sent"
	// and the next tick emails the same person again (issue #169). The
	// reservation also counts the send against the day's counters, so a lost
	// stamp can never let the daily cap over-send either.
	//
	// It also binds the lead to this mailbox, in the same transaction, so every
	// remaining step of this contact's sequence leaves from the address they
	// are about to hear from (issue #401).
	if err := s.sendAdmission(ctx, account); err != nil {
		s.retryCampaignTickLater(ctx, taskRecord)
		return errx.InternalError()
	}
	var reserved bool
	var rerr error
	if releaseDecision != nil {
		reserved, rerr = s.campaignProgressRepo.ReserveReviewedSend(ctx, orgID, campaign.ID, contact.ID, sequence.ID, taskID, account.ID, stepIndex, nextPair.IsNewLead, rendered.Arm, sendTracking, releaseDecision)
	} else {
		reserved, rerr = s.campaignProgressRepo.ReserveSend(ctx, campaign.ID, contact.ID, sequence.ID, taskID, account.ID, nextPair.IsNewLead, rendered.Arm, sendTracking)
	}
	if rerr != nil {
		// The attempt could not be made durable, so it must not be made at all.
		// Retry the whole task rather than sending something nothing remembers.
		errs.CaptureException(rerr)
		s.taskRepo.RecordTaskFailure(ctx, taskID, "Could not reserve the send", rerr.Error())
		s.recordSchedulerFailure(ctx, campaign.ID, "send_reservation_failed",
			fmt.Sprintf("Could not record the send to %s before dispatching it; retrying", contact.Email), rerr)
		s.retryCampaignTickLater(ctx, taskRecord)
		executionStatus = "failed"
		return errx.InternalError()
	}
	if !reserved {
		// The claim was refused: another tick already has this (contact, step)
		// in flight or delivered, or the lead was paused in the moment between
		// the gate above and this transaction. End this one instead of sending,
		// and keep the chain alive for whoever is next. Which of the two it was
		// is worth recording, so a pause that landed on a send does not read as
		// a duplicate.
		outcome, why := "skipped_duplicate", "campaign send skipped: the step is already in flight or sent"
		if raced, rherr := s.campaignProgressRepo.GetLeadHold(ctx, campaign.ID, contact.ID); rherr == nil && raced != nil {
			outcome, why = "skipped_paused", "campaign send skipped: the lead was paused as the send was reserved"
		}
		log.Warn().Str("campaign_id", campaign.ID.String()).Str("task_id", taskID.String()).
			Str("contact_id", contact.ID.String()).Str("sequence_id", sequence.ID.String()).
			Msg(why)
		_ = s.taskRepo.UpdateTaskStatusWithLock(ctx, taskID, outcome)
		_ = s.createCampaignTask(ctx, campaign.ID, accountID, nextTime)
		executionStatus = "completed"
		return nil
	}
	// A copy change that landed before the claim is sent next pass, never the copy read before it.
	if changed, cerr := s.leadCopyChanged(ctx, campaign.ID, contact.ID, sequence.ID, override, usedAI); changed || cerr != nil {
		relCtx, cancel := failurePathContext(ctx)
		relErr := s.campaignProgressRepo.ReleaseSend(relCtx, campaign.ID, contact.ID, sequence.ID, nextPair.IsNewLead)
		cancel()
		if relErr != nil {
			errs.CaptureException(relErr)
		}
		reason := "The lead's copy changed while this send was prepared"
		if cerr != nil {
			reason = cerr.Error()
		}
		s.taskRepo.RecordTaskFailure(ctx, taskID, "Send postponed for the lead's latest copy", reason)
		s.retryCampaignTickLater(ctx, taskRecord)
		executionStatus = "failed"
		return errx.InternalError()
	}

	// STEP 16: Send email to worker via Kafka
	emailMsg := EmailMessage{
		From:           account.Email,
		To:             []string{contact.Email},
		CC:             copyCC,
		BCC:            copyBCC,
		Subject:        subject,
		BodyHTML:       bodyHTML,
		BodyPlain:      bodyPlain,
		MessageID:      messageID,
		IsWarmup:       false,
		Tracking:       tracking,
		UnsubscribeURL: headerURL,
		Attachments:    attachmentRefs,
	}
	if threadParent != nil {
		emailMsg.InReplyTo = threadParent.MessageID
		// The whole conversation, whichever mailbox sent each step, so the
		// recipient's client threads a follow-up from another address too.
		emailMsg.References = mailhdr.ConversationReferences(append(threadParent.References, threadParent.MessageID))
		// The provider handle needs two things the headers do not. It is
		// meaningless outside the mailbox that owns it, and Gmail will not
		// file a message in a thread whose subject it does not match, so it
		// only goes on a message actually carrying the conversation's
		// subject. Offering one Gmail would refuse costs a failed send; going
		// without it costs the thread in the sender's own mailbox, and the
		// recipient still sees a reply.
		if threadParent.SenderID == account.ID && threadParent.Subject != "" && threadSubject == threadParent.Subject {
			emailMsg.ThreadID = threadParent.ThreadID
		}
	}

	// Now there is a send in flight, and the live panel may say so: this is
	// the one event that carries "active", and it always names the contact.
	if s.streamingPublisher != nil {
		s.streamingPublisher.PublishTaskProgress(ctx, s.sendProgress(ctx, campaign, taskID, contact, sequence, "active", processedCount, totalEmails, totalContacts))
	}

	if err := s.emailSender.Send(ctx, taskID, emailMsg, *account); err != nil {
		// The send never reached a worker. Nothing is stamped sent, and the
		// next pass follows shortly (below).
		//
		// What happens to the reservation depends on why:
		//   - the publish itself failed: ambiguous, the bus may have taken it,
		//     so the reservation stands for the worker's result or the reclaimer
		//   - no live worker holds the mailbox, or its liveness could not be read:
		//     not the lead's doing, so the step is given back whole; the next
		//     pass passes an offline mailbox over
		//   - anything else: the step is given back as a failed attempt, so a
		//     lead that can never be handed off is dropped after the usual
		//     number of tries instead of being retried every minute for ever
		released := errors.Is(err, errDispatchReleased)
		switch {
		case released: // CancelOutbound already released and logged this reservation.
		case errors.Is(err, ErrSendDispatchUnknown):
		case errors.Is(err, ErrWorkerOffline), errors.Is(err, ErrWorkerUnconfirmed) || errors.Is(err, repository.ErrSendAdmissionDenied):
			relCtx, cancel := failurePathContext(ctx)
			relErr := s.campaignProgressRepo.ReleaseSend(relCtx, campaign.ID, contact.ID, sequence.ID, nextPair.IsNewLead)
			cancel()
			if relErr != nil {
				errs.CaptureException(relErr)
				log.Error().Err(relErr).Str("campaign_id", campaign.ID.String()).Str("task_id", taskID.String()).Msg("Failed to release the reservation for a send that never left; the reclaimer will retry it")
			}
		default:
			if _, _, rolledBack, ferr := s.campaignProgressRepo.RecordSendFailure(ctx, campaign.ID, contact.ID, sequence.ID, err.Error()); ferr != nil {
				errs.CaptureException(ferr)
			} else if rolledBack {
				if derr := s.campaignRepo.DecrementCampaignDailySend(ctx, campaign.ID, time.Now(), nextPair.IsNewLead); derr != nil {
					log.Warn().Err(derr).Str("campaign_id", campaign.ID.String()).Msg("could not give back the failed hand-off's daily count")
				}
			}
		}
		failureCode := campaignDispatchFailureCode(err)
		if !released {
			s.taskRepo.RecordTaskFailure(ctx, taskID, "Send failed", err.Error())
		}
		// A send held back before it left is a postponement, not something to act on.
		deferredMessage, deferred := models.AdmissionDeferredMessage(contact.Email, failureCode)
		if !released && s.campaignLogRepo != nil {
			eventType, level := "email_failed", "error"
			message := fmt.Sprintf("%s%s's email, will retry: %s", models.DispatchFailedLogPrefix, contact.Email, err.Error())
			if deferred {
				eventType, level, message = "email_deferred", "info", deferredMessage
			}
			s.campaignLogRepo.CreateLog(ctx, &repository.CampaignLogEntry{
				CampaignID: campaign.ID,
				EventType:  eventType,
				Message:    message,
				Metadata: map[string]interface{}{
					"level":       level,
					"code":        failureCode,
					"contact_id":  contact.ID.String(),
					"sequence_id": sequence.ID.String(),
					"account_id":  account.ID.String(),
					"error":       err.Error(),
					"will_retry":  true,
				},
			})
		}
		// Publish task failure to Pub/Sub
		if s.streamingPublisher != nil {
			s.streamingPublisher.PublishTaskStatus(ctx, campaign.UserID, taskID, pubsub.EventTaskFailed, "Failed to send email", map[string]string{
				"campaign_id": campaign.ID.String(),
				"contact_id":  contact.ID.String(),
				"error":       err.Error(),
				"code":        failureCode,
			})

			progressStatus := "failed"
			if deferred {
				progressStatus = "deferred"
			}
			s.streamingPublisher.PublishTaskProgress(ctx, s.sendProgress(ctx, campaign, taskID, contact, sequence, progressStatus, processedCount, totalEmails, totalContacts))
		}
		// The pass ends here, and the campaign's next one follows shortly
		// rather than waiting on the reconciler: it re-picks a mailbox, and one
		// its worker cannot take a send is no longer offered. A pass is a
		// wakeup, not a send to replay, so it is not dead-lettered; a replay
		// would run beside the chain that already moved on.
		if cerr := s.createCampaignTask(ctx, campaign.ID, account.ID, time.Now().Add(config.CampaignTickRetrySeconds*time.Second)); cerr != nil {
			log.Warn().Err(cerr).Str("campaign_id", campaign.ID.String()).Str("task_id", taskID.String()).Msg("Failed to schedule the campaign's next pass after a send that never left")
			// The pass's deadline may have run out during the send; the
			// safety net closes it and seeds the next on a fresh context.
			s.keepChainAfterFailure(task.TaskId, false)
		}
		executionStatus = "completed"
		return nil
	}

	handedOff = true

	// STEP 16: Store sent email metadata (encrypted) in database
	// Note: Full email stored in Cassandra by email sync service
	taskRecord.MessageID = messageID
	taskRecord.Status = "completed"

	// STEP 17: Stamp the step sent. The reservation already made the attempt
	// durable, so this is the timing stamp follow-up pacing reads, not the
	// duplicate guard — but losing it still parks the lead, so retry it, and
	// escalate rather than whispering when every retry fails. The worker's own
	// EMAIL_SENT repairs it downstream if it never lands.
	// Today's counters were bumped by the reservation, inside the same
	// transaction, so the new-lead/day cap can never under-count.
	stamped, err := s.stampSendRecorded(ctx, campaign.ID, contact.ID, sequence.ID, taskID)
	if err == nil && !stamped {
		// The step was walked back before the stamp, by the worker's start check
		// or by the worker's own failure result; that path logged it.
		log.Info().Str("campaign_id", campaign.ID.String()).Str("task_id", taskID.String()).Msg("campaign step no longer reserved by this send; not recording it sent")
		s.endReleasedSend(ctx, campaign, taskID, account.ID, nextTime, processedCount, totalEmails, totalContacts)
		executionStatus = "completed"
		return nil
	}
	if err != nil {
		errs.CaptureException(err)
		log.Error().Err(err).Str("campaign_id", campaign.ID.String()).Str("task_id", taskID.String()).Str("contact_id", contact.ID.String()).Msg("Failed to record email sent; the worker result will repair the stamp")
		if s.campaignLogRepo != nil {
			s.campaignLogRepo.CreateLog(ctx, &repository.CampaignLogEntry{
				CampaignID: campaign.ID,
				EventType:  "progress_write_failed",
				Message:    fmt.Sprintf("The email to %s was sent but recording it failed; it will not be sent again", contact.Email),
				Metadata: map[string]interface{}{
					"level":       "error",
					"code":        "PROGRESS_WRITE_FAILED",
					"contact_id":  contact.ID.String(),
					"sequence_id": sequence.ID.String(),
					"error":       err.Error(),
				},
			})
		}
	}

	// STEP 18: Mark task as completed. A start-check release that landed after
	// the stamp wins: nothing went out, so nothing is reported as sent.
	released, err := s.taskRepo.CompleteSendTask(ctx, taskID)
	if err != nil {
		errs.CaptureException(err)
		return errx.InternalError()
	}
	if released {
		log.Info().Str("campaign_id", campaign.ID.String()).Str("task_id", taskID.String()).Msg("campaign send released at its start check after the stamp; not reporting it sent")
		s.endReleasedSend(ctx, campaign, taskID, account.ID, nextTime, processedCount, totalEmails, totalContacts)
		executionStatus = "completed"
		return nil
	}

	// Publish campaign progress summary to Pub/Sub for real-time dashboard updates
	if s.streamingPublisher != nil {
		if progress, pErr := s.campaignProgressRepo.GetCampaignProgress(ctx, campaign.ID); pErr == nil && progress != nil {
			s.streamingPublisher.PublishCampaignProgress(ctx, campaign.UserID, campaign.ID, progress)
		}
	}

	// Log email sent
	if s.campaignLogRepo != nil {
		s.campaignLogRepo.CreateLog(ctx, &repository.CampaignLogEntry{
			CampaignID: campaign.ID,
			EventType:  "email_sent",
			Message:    fmt.Sprintf("Email sent to %s", contact.Email),
			Metadata: map[string]interface{}{
				"contact_id":  contact.ID.String(),
				"sequence_id": sequence.ID.String(),
				"account_id":  account.ID.String(),
			},
		})
	}

	// This contact's sequence changed address. It only happens when the mailbox
	// they had been hearing from stopped being one this campaign can send from
	// (disconnected, taken off its sending accounts, resting, or held by warmup
	// health), and it is the kind of thing an owner should find in the activity
	// log rather than in a confused reply. A campaign that rotates follow-ups
	// changes address on purpose, so it is not logged there.
	if prev := nextPair.AssignedSender; prev != nil && *prev != account.ID && s.campaignLogRepo != nil && !campaign.FollowUpSender.Rotates() {
		from := "its previous mailbox"
		if old, oerr := s.emailRepo.GetByID(ctx, *prev); oerr == nil && old != nil {
			from = old.Email
		}
		s.campaignLogRepo.CreateLog(ctx, &repository.CampaignLogEntry{
			CampaignID: campaign.ID,
			EventType:  "sender_reassigned",
			Message: fmt.Sprintf("%s now hears from %s: %s can no longer send for this campaign",
				contact.Email, account.Email, from),
			Metadata: map[string]interface{}{
				"contact_id":      contact.ID.String(),
				"account_id":      account.ID.String(),
				"prev_account_id": prev.String(),
			},
		})
	}

	// STEP 18.5: Advance the explicit-sender rotation cursor on a GENUINE send
	// only (single atomic UPDATE), so round_robin/least_recently_used cursors
	// stay coherent and a send-failure/skip never bumps them. The UPDATE is
	// scoped to (campaign_id, email_account_id), so it's a harmless no-op for
	// tag/all-resolved mailboxes that have no campaign_senders row.
	if err := s.campaignRepo.AdvanceCampaignSender(ctx, campaign.ID, account.ID); err != nil {
		log.Warn().Err(err).Str("campaign_id", campaign.ID.String()).Str("task_id", taskID.String()).Msg("Failed to advance campaign sender cursor")
	}

	// Publish task completion to Pub/Sub
	if s.streamingPublisher != nil {
		s.streamingPublisher.PublishTaskStatus(ctx, campaign.UserID, taskID, pubsub.EventTaskCompleted, "Email sent successfully", map[string]string{
			"campaign_id": campaign.ID.String(),
			"contact_id":  contact.ID.String(),
		})

		// EMAIL_SENT (org-scoped): the whole team sees the send + which
		// lead/step fired, live in the campaign view. It is also what ends
		// the "Sending..." card the active event above opened.
		s.streamingPublisher.PublishEmailSent(ctx, s.sendProgress(ctx, campaign, taskID, contact, sequence, "completed", processedCount+1, totalEmails, totalContacts))
	}

	// STEP 19: Publish events to Kafka
	s.publishEmailSentEvent(ctx, taskRecord, account, campaign, contact, sequence, subject, bodyPlain)

	// STEP 20: Create next campaign task. The successor serves whichever lead
	// is due next, so it must never be shaped for the contact just emailed:
	// send-time optimization used to push it to that contact's next preferred
	// hour (tomorrow 09:00 by default after 17:00 UTC), leaving every other
	// lead queued for a day. Recipient-time placement belongs in slot
	// selection for the selected contact (issue #156), not here.
	if err := s.createCampaignTask(ctx, campaign.ID, account.ID, nextTime); err != nil {
		// Log but don't fail the current task
		log.Warn().Err(err).Str("campaign_id", campaign.ID.String()).Str("task_id", taskID.String()).Msg("Failed to create next campaign task")
	}

	executionStatus = "completed"
	return nil
}

func campaignDispatchFailureCode(err error) string {
	if code := repository.SendAdmissionCode(err); code != "" {
		return code
	}
	switch {
	case errors.Is(err, ErrWorkerOffline), errors.Is(err, ErrWorkerUnconfirmed):
		return "WORKER_UNAVAILABLE"
	case errors.Is(err, ErrSendDispatchUnknown):
		return "SEND_DISPATCH_UNKNOWN"
	default:
		return "SEND_FAILED"
	}
}

// threadParent resolves the email this step should be sent as a reply to, or
// nil when it must open a new conversation: the step has reply-in-thread
// turned off, the contact has had nothing from this campaign yet, or the
// previous send left no Message-ID to reference.
//
// A lookup failure is never fatal. Losing the thread costs the recipient a
// tidy conversation; refusing the send costs them the email, so a database
// error here degrades to a new thread and is logged.
func (s *tasksService) threadParent(ctx context.Context, campaignID, contactID uuid.UUID, sequence *Sequence) *repository.ThreadParent {
	if sequence == nil || !sequence.ThreadReply {
		return nil
	}
	parent, err := s.campaignProgressRepo.ThreadParentForLead(ctx, campaignID, contactID)
	if err != nil {
		log.Warn().Err(err).Str("campaign_id", campaignID.String()).Str("contact_id", contactID.String()).
			Msg("Could not resolve the thread to reply on; sending as a new conversation")
		return nil
	}
	if parent == nil || parent.MessageID == "" {
		return nil
	}
	return parent
}

// threadSubject is the subject a step inherits from the conversation it is
// replying on, or "" when it writes its own (the switch is off, there is no
// earlier email, or the conversation has no subject yet).
//
// The parent answers it whenever there is one, because that is read off what
// the contact was actually sent. The campaign's own step order is the fallback
// for when there is not, and it only has to run for a step with no subject of
// its own: a previous send the worker never confirmed leaves no parent, and a
// threading step authored in the composer has nothing to fall back on, so
// without this it would ship a blank Subject header. A step that does have a
// subject already has something to send, which keeps this off the first-touch
// path, where there is never a parent and never anything to inherit.
func (s *tasksService) threadSubject(ctx context.Context, campaignID uuid.UUID, sequence *Sequence, parent *repository.ThreadParent) string {
	if sequence == nil || !sequence.ThreadReply {
		return ""
	}
	if parent != nil && parent.Subject != "" {
		return parent.Subject
	}
	if strings.TrimSpace(sequence.Subject) != "" {
		return ""
	}
	seqs, err := s.campaignRepo.GetSequencesByCampaignID(ctx, campaignID)
	if err != nil {
		log.Warn().Err(err).Str("campaign_id", campaignID.String()).
			Msg("Could not read the campaign's steps for the conversation subject")
		return ""
	}
	for i := range seqs {
		if seqs[i].ID != sequence.ID {
			continue
		}
		// StepSubject returns the step's own when there is nothing to inherit,
		// which is not an inherited subject and must not read as one.
		if sub := models.StepSubject(seqs, i); sub != sequence.Subject {
			return sub
		}
	}
	return ""
}

// autoPauseCampaign pauses a campaign when no active email accounts are available.
// Uses advisory lock to prevent concurrent auto-pause from multiple tasks.
// autoPauseReason turns a no-mailbox scheduling error into the sentence the
// owner reads in the activity log. The narrower sentinels wrap
// ErrNoEmailAccounts, so they must be tested first; the difference between them
// is the difference between "fix your DNS", "widen your sending window", and
// "connect a mailbox".
func autoPauseReason(err error) string {
	switch {
	case errors.Is(err, scheduler.ErrDomainAuthFailing):
		return "Campaign auto-paused: every mailbox is sending from a domain that fails SPF or DMARC authentication"
	case errors.Is(err, scheduler.ErrNoEligibleMailbox):
		return "Campaign auto-paused: no mailbox can send under its current sending settings (check each mailbox's sending behaviour profile and timezone)"
	default:
		return "Campaign auto-paused: no active email accounts available"
	}
}

// UndeliverablePauseReason is the activity-log line for a campaign parked
// because verification refused every remaining lead.
func UndeliverablePauseReason(n int) string {
	return fmt.Sprintf("Campaign paused: %d remaining lead(s) were refused by address verification. Re-verify them or mark them deliverable to continue", n)
}

// completeCampaign closes a finished campaign and delivers campaign.completed
// only from the call that closed it, so concurrent completers announce once.
func (s *tasksService) completeCampaign(ctx context.Context, campaign *models.Campaign, reason string) error {
	closed, err := s.campaignRepo.MarkCompleted(ctx, campaign.ID)
	if err != nil || !closed {
		return err
	}
	if s.advanced != nil && campaign.OrganizationID != nil {
		s.advanced.EmitCampaignEvent(ctx, *campaign.OrganizationID, models.WebhookEventCampaignCompleted, map[string]any{
			"campaign_id":   campaign.ID.String(),
			"campaign_name": campaign.Name,
			"reason":        reason,
		})
	}
	return nil
}

// completionReason names why the scheduler ended a campaign: all_sent or end_date.
func completionReason(err error) string {
	if errors.Is(err, scheduler.ErrCampaignEnded) {
		return "end_date"
	}
	return "all_sent"
}

// pauseUndeliverable parks a campaign whose only remaining leads were refused
// by verification. Resumable: re-verifying or marking them deliverable
// restarts it.
func (s *tasksService) pauseUndeliverable(ctx context.Context, campaignID, taskID uuid.UUID, n int) {
	s.campaignRepo.UpdateStatusWithLock(ctx, campaignID, "paused_undeliverable")
	if taskID != uuid.Nil {
		s.taskRepo.UpdateTaskStatus(ctx, taskID, "completed")
	}
	if s.campaignLogRepo != nil {
		s.campaignLogRepo.CreateLog(ctx, &repository.CampaignLogEntry{
			CampaignID: campaignID,
			EventType:  "auto_paused",
			Message:    UndeliverablePauseReason(n),
			Metadata:   map[string]interface{}{"undeliverable": n},
		})
	}
	if s.streamingPublisher != nil {
		// Org-scoped so every teammate's list and badge see the pause, with the
		// exact status rather than "completed".
		event := &pubsub.CampaignEvent{
			BaseEvent:  pubsub.BaseEvent{EventType: pubsub.EventCampaignUpdated},
			CampaignID: campaignID.String(),
			Status:     "paused_undeliverable",
		}
		if c, err := s.campaignRepo.GetByID(ctx, campaignID); err == nil && c != nil {
			event.UserID, event.OrgID, event.Name = c.UserID, campaignOrgID(c), c.Name
		}
		s.streamingPublisher.PublishCampaignEvent(ctx, event)
	}
}

// CampaignIdleEventType is the activity log entry written when a continuous
// campaign runs out of leads and waits; CampaignIdleMessage is its text.
const (
	CampaignIdleEventType = "idle"
	CampaignIdleMessage   = "Waiting for new leads: every lead has finished the sequence. The campaign stays active and sends to leads as they arrive."
)

// HeldLeadsMessage is the activity-log line for a campaign whose only remaining
// leads are paused.
func HeldLeadsMessage(n int) string {
	lead := "lead is"
	if n != 1 {
		lead = "leads are"
	}
	return fmt.Sprintf("Waiting: %d %s paused or waiting for review. The campaign stays active and continues when they resume or are approved.", n, lead)
}

// CampaignHeldEventType is the activity log entry for a campaign waiting on
// paused leads.
const CampaignHeldEventType = "waiting_on_paused_leads"

// parkHeldLeads leaves a campaign active when the only thing left to send to is
// a lead somebody parked. It is deliberately NOT idleCampaign: that one is for
// a continuous campaign out of leads and its MarkIdle refuses a campaign that
// is not continuous, which would leave this case silent. Nothing here changes
// the status — the campaign IS active, it is waiting — and the log line is
// written once per wait rather than once per pass.
func (s *tasksService) parkHeldLeads(ctx context.Context, campaign *models.Campaign, taskID uuid.UUID, n int) {
	if taskID != uuid.Nil {
		s.taskRepo.UpdateTaskStatus(ctx, taskID, "completed")
	}
	if s.campaignLogRepo == nil {
		return
	}
	wrote, err := s.campaignLogRepo.CreateLogOnce(ctx, &repository.CampaignLogEntry{
		CampaignID: campaign.ID,
		EventType:  CampaignHeldEventType,
		Message:    HeldLeadsMessage(n),
		Metadata:   map[string]interface{}{"paused_leads": n},
	}, "paused_leads", strconv.Itoa(n), time.Now().Add(-campaignHeldLogWindow))
	if err != nil {
		log.Warn().Err(err).Str("campaign_id", campaign.ID.String()).Msg("could not record the paused-lead wait")
		return
	}
	if wrote && s.streamingPublisher != nil {
		s.streamingPublisher.PublishCampaignEvent(ctx, &pubsub.CampaignEvent{
			BaseEvent:  pubsub.BaseEvent{EventType: pubsub.EventCampaignIdle, UserID: campaign.UserID},
			OrgID:      campaignOrgID(campaign),
			CampaignID: campaign.ID.String(),
			Name:       campaign.Name,
			Status:     campaign.Status,
		})
	}
}

// campaignHeldLogWindow keeps the wait from filling the activity feed: the
// reconciler re-checks every pass, and the fact does not change between them.
const campaignHeldLogWindow = 6 * time.Hour

// idleCampaign parks a continuous campaign that has nothing left to send. It
// stays active with no chain: a lead add wakes it, and the reconciler re-checks
// it every pass. Logged and broadcast once per wait, not once per pass.
func (s *tasksService) idleCampaign(ctx context.Context, campaign *models.Campaign, taskID uuid.UUID) {
	if taskID != uuid.Nil {
		s.taskRepo.UpdateTaskStatus(ctx, taskID, "completed")
	}
	transitioned, err := s.campaignRepo.MarkIdle(ctx, campaign.ID)
	if err != nil {
		log.Warn().Err(err).Str("campaign_id", campaign.ID.String()).Msg("could not mark the campaign idle")
		return
	}
	if !transitioned {
		return
	}
	if s.campaignLogRepo != nil {
		s.campaignLogRepo.CreateLog(ctx, &repository.CampaignLogEntry{
			CampaignID: campaign.ID,
			EventType:  CampaignIdleEventType,
			Message:    CampaignIdleMessage,
		})
	}
	if s.streamingPublisher != nil {
		s.streamingPublisher.PublishCampaignEvent(ctx, &pubsub.CampaignEvent{
			BaseEvent:  pubsub.BaseEvent{EventType: pubsub.EventCampaignIdle, UserID: campaign.UserID},
			OrgID:      campaignOrgID(campaign),
			CampaignID: campaign.ID.String(),
			Name:       campaign.Name,
			Status:     "active",
		})
	}
}

// clearIdle ends an idle wait once the campaign has something to send again.
func (s *tasksService) clearIdle(ctx context.Context, campaign *models.Campaign) {
	if campaign.IdleSince == nil {
		return
	}
	if err := s.campaignRepo.ClearIdle(ctx, campaign.ID); err != nil {
		log.Warn().Err(err).Str("campaign_id", campaign.ID.String()).Msg("could not clear the campaign's idle mark")
	}
}

// autoPauseCampaign parks a campaign that has nothing it can send from. The
// reason is carried through to the activity log because "paused_no_accounts"
// covers several very different fixes (connect a mailbox, widen a sending
// window, repair DNS) and the status alone cannot tell them apart.
//
// It is deliberately LOUD. This runs unattended, hours after anyone touched
// the campaign, and a pause nobody is told about is a campaign that quietly
// stops sending: an error-level line in the operator's log, an error-level
// entry in the activity feed so the dashboard tints it red, and an org-scoped
// realtime pulse so every teammate's campaign list moves to "paused — no
// accounts" without a refresh.
func (s *tasksService) autoPauseCampaign(ctx context.Context, campaignID, taskID uuid.UUID, reason string) {
	s.campaignRepo.UpdateStatusWithLock(ctx, campaignID, "paused_no_accounts")
	if taskID != uuid.Nil {
		s.taskRepo.UpdateTaskStatus(ctx, taskID, "completed")
	}

	log.Error().Str("campaign_id", campaignID.String()).Str("reason", reason).
		Msg("campaign auto-paused: no mailbox can send for it")

	// CreateLogOnce, not CreateLog: the reconciler re-checks paused campaigns
	// too, and a repeat of the SAME reason must not fill the feed or re-pulse
	// the dashboard every pass. Keyed on the reason rather than the code, so a
	// pause whose cause changed (DNS, then no mailbox at all) still says so.
	// The write also reports whether this pause is news, which is what gates
	// the announcement below.
	if s.campaignLogRepo == nil {
		return
	}
	entry := &repository.CampaignLogEntry{
		CampaignID: campaignID,
		EventType:  "auto_paused",
		Message:    reason,
		Metadata: map[string]interface{}{
			"level":  "error",
			"code":   "no_accounts",
			"reason": reason,
		},
	}
	written, err := s.campaignLogRepo.CreateLogOnce(ctx, entry, "reason", reason, time.Now().Add(-time.Hour))
	if err != nil || !written || s.streamingPublisher == nil {
		return
	}
	campaign, gerr := s.campaignRepo.GetByID(ctx, campaignID)
	if gerr != nil || campaign == nil {
		return
	}
	s.streamingPublisher.PublishCampaignEvent(ctx, &pubsub.CampaignEvent{
		BaseEvent:  pubsub.BaseEvent{EventType: pubsub.EventCampaignPaused, UserID: campaign.UserID},
		OrgID:      campaignOrgID(campaign),
		CampaignID: campaignID.String(),
		Name:       campaign.Name,
		Status:     "paused_no_accounts",
	})
}

// haltOrglessCampaign stops a campaign that reached the send path with no
// organization. Suppression and the entitlement gate are both org-scoped, so
// there is no way to honour an unsubscribe, bounce or complaint for this
// campaign — it is parked rather than sent unchecked. Since migration 000092
// made campaigns.organization_id NOT NULL this should be unreachable, so it is
// also reported: reaching it means tenancy was lost somewhere else.
func (s *tasksService) haltOrglessCampaign(ctx context.Context, campaignID, taskID uuid.UUID) {
	const reason = "Campaign paused: it has no workspace, so unsubscribes, bounces and complaints cannot be checked before sending. Contact support to reattach it."

	errs.CaptureException(fmt.Errorf("campaign %s reached the send path with no organization", campaignID))
	log.Error().Str("campaign_id", campaignID.String()).Str("task_id", taskID.String()).
		Msg("campaign send blocked: no organization, suppression cannot be enforced")

	if err := s.campaignRepo.UpdateStatusWithLock(ctx, campaignID, "paused"); err != nil {
		errs.CaptureException(err)
	}
	s.taskRepo.UpdateTaskStatus(ctx, taskID, "cancelled")
	if s.campaignLogRepo != nil {
		s.campaignLogRepo.CreateLog(ctx, &repository.CampaignLogEntry{
			CampaignID: campaignID,
			EventType:  "auto_paused",
			Message:    reason,
			Metadata:   map[string]interface{}{"level": "error", "code": "no_organization"},
		})
	}
}

// executeActionNode runs the control-plane side effect for a non-email node.
// "wait" and "end" have no side effect (their behaviour is timing / routing
// only); the others reuse existing repos/services. Everything here is
// control-plane — the worker is never involved for an action node.
func (s *tasksService) executeActionNode(ctx context.Context, campaign *models.Campaign, contact *models.Contact, sequenceID uuid.UUID, cfg *models.ActionConfig) error {
	switch cfg.Type {
	case "wait", "end", "":
		return nil
	case "ai_step":
		return s.execSequenceAIAgentStep(ctx, campaign, contact, sequenceID, cfg)
	case "add_tag":
		if cfg.CategoryID == nil || campaign.OrganizationID == nil {
			return nil
		}
		if _, xerr := s.contactRepo.Update(ctx, campaign.UserID, contact.ID.String(), *campaign.OrganizationID, &models.UpdateContact{
			AddCategories: []string{cfg.CategoryID.String()},
		}); xerr != nil {
			return xerr
		}
		return nil
	case "remove_tag":
		if cfg.CategoryID == nil || campaign.OrganizationID == nil {
			return nil
		}
		if _, xerr := s.contactRepo.Update(ctx, campaign.UserID, contact.ID.String(), *campaign.OrganizationID, &models.UpdateContact{
			RemoveCategories: []string{cfg.CategoryID.String()},
		}); xerr != nil {
			return xerr
		}
		return nil
	case "add_to_segment", "remove_from_segment":
		if cfg.SegmentID == nil || campaign.OrganizationID == nil || s.segmentRepo == nil {
			return nil
		}
		mode := models.SegmentMemberInclude
		if cfg.Type == "remove_from_segment" {
			mode = models.SegmentMemberExclude
		}
		if _, xerr := s.segmentRepo.SetMembers(ctx, *campaign.OrganizationID, *cfg.SegmentID, []uuid.UUID{contact.ID}, mode); xerr != nil {
			return xerr
		}
		return nil
	case "label_email":
		// Apply unibox labels to the contact's most recent conversation. A no-op
		// when the contact has no thread yet (returns "" thread, nil error).
		if len(cfg.LabelIDs) == 0 || campaign.OrganizationID == nil {
			return nil
		}
		if _, xerr := s.advanced.LabelLatestThreadForContact(ctx, *campaign.OrganizationID, contact.Email, cfg.LabelIDs); xerr != nil {
			return xerr
		}
		return nil
	case "unsubscribe":
		if campaign.OrganizationID == nil {
			return nil
		}
		if xerr := s.advanced.Unsubscribe(ctx, *campaign.OrganizationID, campaign.ID, contact.ID); xerr != nil {
			return xerr
		}
		return nil
	case "create_task":
		if s.advanced == nil || campaign.OrganizationID == nil {
			return nil
		}
		owner, perr := uuid.Parse(campaign.UserID)
		if perr != nil {
			return nil
		}
		title := strings.TrimSpace(cfg.TaskTitle)
		if title == "" {
			name := strings.TrimSpace(contact.FirstName + " " + contact.LastName)
			if name == "" {
				name = contact.Email
			}
			title = "Follow up: " + name
		}
		// Per-step assignee; fall back to the campaign owner only when neither a
		// user nor a team is chosen (a team-assigned task has no single owner).
		assignee := cfg.TaskAssignedTo
		if assignee == nil && cfg.TaskAssignedTeamID == nil {
			assignee = &owner
		}
		// Task types are user-managed free text; pass the configured name
		// through (empty = untyped).
		cid := contact.ID
		data := &models.CreateCRMTask{
			ContactID:      &cid,
			Title:          title,
			Type:           cfg.TaskType,
			Priority:       cfg.TaskPriority,
			AssignedTo:     assignee,
			AssignedTeamID: cfg.TaskAssignedTeamID,
		}
		if cfg.TaskDueOffsetDays != nil {
			due := time.Now().UTC().AddDate(0, 0, *cfg.TaskDueOffsetDays)
			data.DueDate = &due
		}
		if _, xerr := s.advanced.CreateContactTask(ctx, *campaign.OrganizationID, owner, data); xerr != nil {
			return xerr
		}
		return nil
	case "create_deal":
		if s.advanced == nil || campaign.OrganizationID == nil {
			return nil
		}
		if cfg.DealPipelineID == nil || cfg.DealStageID == nil {
			// Misconfigured node (no pipeline/stage chosen): skip rather than fail
			// the whole chain.
			return nil
		}
		owner, perr := uuid.Parse(campaign.UserID)
		if perr != nil {
			return nil
		}
		// Deal name supports the same {{.FirstName}}/{{.Company}} templating other
		// campaign copy uses; fall back to a contact-derived name when blank.
		name := RenderTemplate(strings.TrimSpace(cfg.DealName), *contact)
		if name == "" {
			cn := strings.TrimSpace(contact.FirstName + " " + contact.LastName)
			if cn == "" {
				cn = contact.Email
			}
			name = "Deal: " + cn
		}
		currency := strings.TrimSpace(cfg.DealCurrency)
		if currency == "" {
			currency = "USD"
		}
		cid := contact.ID
		cmpID := campaign.ID
		data := &models.CreateDeal{
			PipelineID: *cfg.DealPipelineID,
			StageID:    *cfg.DealStageID,
			ContactID:  &cid,
			Name:       name,
			Value:      cfg.DealValue,
			Currency:   currency,
			CampaignID: &cmpID,
			AssignedTo: &owner,
		}
		if _, xerr := s.advanced.CreateContactDeal(ctx, *campaign.OrganizationID, owner, data); xerr != nil {
			return xerr
		}
		return nil
	case "move_deal_stage":
		if s.advanced == nil || campaign.OrganizationID == nil {
			return nil
		}
		if cfg.DealPipelineID == nil || cfg.DealStageID == nil {
			return nil
		}
		moved, xerr := s.advanced.MoveContactDealStage(ctx, *campaign.OrganizationID, contact.ID, *cfg.DealPipelineID, *cfg.DealStageID)
		if xerr != nil {
			return xerr
		}
		if moved == nil {
			// No open deal in the target pipeline: documented no-op. Log it so the
			// gap is observable instead of silently doing nothing.
			log.Info().
				Str("campaign_id", campaign.ID.String()).
				Str("contact_id", contact.ID.String()).
				Str("pipeline_id", cfg.DealPipelineID.String()).
				Msg("move_deal_stage no-op: contact has no open deal in pipeline")
		}
		return nil
	case "run_automation":
		if s.automationRunner == nil || campaign.OrganizationID == nil || cfg.AutomationID == nil {
			return nil
		}
		// Seed the automation's event data with the standard contact/campaign
		// keys so its action templates ({{.contact_email}} etc.) work out of the
		// box; the user-supplied values (rendered per contact) add/override extras.
		data := map[string]any{
			"campaign_id":   campaign.ID.String(),
			"campaign_name": campaign.Name,
			"contact_id":    contact.ID.String(),
			"contact_email": contact.Email,
			"first_name":    contact.FirstName,
			"last_name":     contact.LastName,
			"company":       contact.Company,
			"phone":         contact.Phone,
			// Stable per-(campaign,contact,step) key. Campaign tasks are
			// at-least-once, so a duplicate delivery would re-launch this step;
			// downstream actions (notably a webhook.ping to Zapier/Make) can dedupe
			// on this. The scheduler already routes each step once per lead, so a
			// real double-run is only a narrow retry window, shared by every action.
			"idempotency_key": fmt.Sprintf("campaign:%s:%s:%s", campaign.ID, contact.ID, sequenceID),
		}
		for _, kv := range cfg.AutomationValues {
			key := strings.TrimSpace(kv.Key)
			if key == "" {
				continue
			}
			data[key] = RenderTemplate(kv.Value, *contact)
		}
		return s.automationRunner.RunAutomationByID(ctx, *campaign.OrganizationID, *cfg.AutomationID, data)
	case "fire_event":
		if s.advanced == nil || campaign.OrganizationID == nil {
			return nil
		}
		s.advanced.FireCampaignEvent(ctx, *campaign.OrganizationID, campaign.ID.String(), cfg.EventName, cfg.EventFields, contact)
		return nil
	case "switch":
		return s.execSequenceSwitchStep(ctx, campaign, contact, sequenceID, cfg)
	case "notify":
		return nil
	default:
		return errUnknownAction
	}
}

// errUnknownAction is a step type this release does not run; the contact is held on it rather than moved past it.
var errUnknownAction = errors.New("this step type needs a newer Warmbly release")

// unknownActionRetry is how long a contact waits on a step type this release does not know before it is offered again.
const unknownActionRetry = 15 * time.Minute

// createCampaignTask creates a new campaign task in GCP Cloud Tasks
func (s *tasksService) createCampaignTask(ctx context.Context, campaignID, accountID uuid.UUID, scheduleTime time.Time) error {
	// Create task in database with advisory lock
	newTaskID := uuid.New()
	newTask := &Task{
		ID:             newTaskID,
		TaskType:       "campaign",
		EmailAccountID: accountID,
		Status:         "pending",
		ScheduledAt:    &scheduleTime,
	}

	campaignTask := &CampaignTask{
		TaskID:     newTaskID,
		CampaignID: &campaignID,
	}

	created, err := s.taskRepo.CreateTaskWithLock(ctx, newTask, campaignTask)
	if err != nil {
		return err
	}
	if !created {
		return nil
	}

	// Create GCP Cloud Task
	processTask := &proto.ProcessTask{
		TaskId: newTaskID.String(),
	}

	cloudTaskName, err := s.tasksClient.CreateTask(ctx, processTask, scheduleTime)
	if err != nil {
		// Nothing will fire the row, and while it is pending no other pass can
		// be seeded: take it back so a retry can.
		if derr := s.taskRepo.DeleteTask(context.Background(), newTaskID); derr != nil {
			log.Warn().Err(derr).Str("task_id", newTaskID.String()).Msg("could not remove a campaign pass the task queue refused; overdue reconciliation will")
		}
		return err
	}

	// Update task with cloud task name
	if err := s.taskRepo.UpdateTaskScheduledAt(ctx, newTaskID, scheduleTime, cloudTaskName); err != nil {
		return err
	}

	return nil
}

// sendProgress is one live-activity event: the campaign's overall progress,
// and, when a contact is given, who this send goes to and from which step.
// status is "scheduled" for a wake-up that may send nothing, "active" for a
// send in flight, and "completed" or "failed" for its outcome.
//
// processed counts sent steps, so the percentage is over totalEmails
// (contacts x steps), not over contacts: a six-step campaign used to read
// 100% once every contact had its first email.
func (s *tasksService) sendProgress(ctx context.Context, campaign *models.Campaign, taskID uuid.UUID, contact *models.Contact, sequence *Sequence, status string, processed, totalEmails, totalContacts int) *pubsub.TaskProgressEvent {
	ev := &pubsub.TaskProgressEvent{
		BaseEvent:      pubsub.BaseEvent{UserID: campaign.UserID},
		OrgID:          campaignOrgID(campaign),
		CampaignID:     campaign.ID.String(),
		TaskID:         taskID.String(),
		Status:         status,
		TotalContacts:  totalContacts,
		TotalEmails:    totalEmails,
		ProcessedCount: processed,
	}
	if totalEmails > 0 {
		ev.Progress = min((processed*100)/totalEmails, 100)
	}
	if contact != nil {
		ev.ContactID = contact.ID.String()
		ev.ContactEmail = contact.Email
		ev.ContactName = strings.TrimSpace(contact.FirstName + " " + contact.LastName)
	}
	if sequence != nil {
		ev.SequenceID = sequence.ID.String()
		ev.SequenceName = sequence.Name
		if sequences, err := s.campaignRepo.GetSequencesByCampaignID(ctx, campaign.ID); err == nil {
			for i, seq := range sequences {
				if seq.ID == sequence.ID {
					ev.SequenceIndex = i + 1
					break
				}
			}
		}
	}
	return ev
}

// publishEmailSentEvent publishes email sent event to Kafka
func (s *tasksService) publishEmailSentEvent(
	ctx context.Context,
	task *Task,
	account *Email,
	campaign *Campaign,
	contact *Contact,
	sequence *Sequence,
	subject, bodyPlain string,
) {
	if s.eventsPublisher == nil {
		return
	}

	if err := s.eventsPublisher.PublishEmailSent(ctx, task, account, campaign, contact, sequence); err != nil {
		log.Warn().Err(err).Str("campaign_id", campaign.ID.String()).Str("task_id", task.ID.String()).Msg("Failed to publish email sent event")
	}

	// Fan an opt-in firehose webhook for the send (campaign.email_sent).
	if s.advanced != nil && campaign.OrganizationID != nil {
		data := map[string]any{
			"campaign_id": campaign.ID.String(),
			"contact_id":  contact.ID.String(),
			"sequence_id": sequence.ID.String(),
		}
		if contact.Email != "" {
			data["contact_email"] = contact.Email
		}
		if account != nil {
			data["from_email"] = account.Email
			data["_email_account_id"] = account.ID.String()
		}
		// Private (underscore) keys reach in-process sinks like a connected
		// CRM's activity log, never a customer webhook body.
		data["_task_id"] = task.ID.String()
		data["_subject"] = subject
		data["_body_text"] = bodyPlain
		s.advanced.EmitCampaignEvent(ctx, *campaign.OrganizationID, models.WebhookEventCampaignEmailSent, data)
	}
}

// campaignOrgID returns the campaign's organization id for org-scoped
// realtime events, or "" for legacy orgless rows.
func campaignOrgID(campaign *Campaign) string {
	if campaign == nil || campaign.OrganizationID == nil {
		return ""
	}
	return campaign.OrganizationID.String()
}

// stampSendRecorded writes the sent_at stamp for a send already on the bus,
// retrying a transient database error instead of tolerating it. The email
// cannot be un-sent at this point, so a single failed write used to be enough
// to make routing offer the same step again (issue #169); the reservation now
// prevents that, and these retries keep the lead's pacing correct too.
// False means the task no longer holds the reservation: it was given back.
func (s *tasksService) stampSendRecorded(ctx context.Context, campaignID, contactID, sequenceID, taskID uuid.UUID) (bool, error) {
	var err error
	for attempt := 1; attempt <= config.CampaignSendStampAttempts; attempt++ {
		var stamped bool
		if stamped, err = s.campaignProgressRepo.StampReservedSend(ctx, campaignID, contactID, sequenceID, taskID); err == nil {
			return stamped, nil
		}
		if attempt < config.CampaignSendStampAttempts {
			select {
			case <-ctx.Done():
				return false, err
			case <-time.After(time.Duration(attempt) * 250 * time.Millisecond):
			}
		}
	}
	return false, err
}

// endReleasedSend ends a pass whose send was walked back before it started:
// the live panel stops showing it in flight and the campaign's next pass is booked.
func (s *tasksService) endReleasedSend(ctx context.Context, campaign *Campaign, taskID, accountID uuid.UUID, nextTime time.Time, processed, totalEmails, totalContacts int) {
	if s.streamingPublisher != nil {
		s.streamingPublisher.PublishTaskProgress(ctx, s.sendProgress(ctx, campaign, taskID, nil, nil, "scheduled", processed, totalEmails, totalContacts))
	}
	if cerr := s.createCampaignTask(ctx, campaign.ID, accountID, nextTime); cerr != nil {
		log.Warn().Err(cerr).Str("campaign_id", campaign.ID.String()).Str("task_id", taskID.String()).Msg("Failed to create next campaign task")
	}
}

// holdForThreadParent holds a step that replies in the lead's thread, or any
// non-email node, while an earlier email to them has no confirmed outcome, and
// reports whether it did. The latest email recorded as never sent is given back
// and offered again first. A lookup that fails holds the step too: an unknown
// parent is not an absent one.
func (s *tasksService) holdForThreadParent(ctx context.Context, campaign *models.Campaign, contact *models.Contact, sequence *Sequence, taskID, accountID uuid.UUID, nextTime time.Time) bool {
	state, err := s.campaignProgressRepo.ResolveThreadParent(ctx, campaign.ID, contact.ID, sequence.ID)
	now := time.Now().UTC()
	logger := log.With().Str("campaign_id", campaign.ID.String()).Str("contact_id", contact.ID.String()).Str("sequence_id", sequence.ID.String()).Logger()
	switch {
	case err != nil:
		logger.Warn().Err(err).Msg("could not check the email before this step; holding the step")
	case state.WalkedBack > 0:
		logger.Info().Int("walked_back", state.WalkedBack).Msg("the lead's latest email was never sent; it is offered again before the next step")
		if s.campaignLogRepo != nil {
			_ = s.campaignLogRepo.CreateLog(ctx, &repository.CampaignLogEntry{CampaignID: campaign.ID, EventType: "email_deferred",
				Message:  fmt.Sprintf("The next step for %s waits: the email before it was never sent, so that email is offered again first.", contactLabel(contact)),
				Metadata: map[string]interface{}{"level": "info", "code": "THREAD_PARENT_UNSENT", "contact_id": contact.ID.String(), "sequence_id": sequence.ID.String()}})
		}
	case state.PendingSince != nil:
		if now.Sub(*state.PendingSince) >= config.CampaignThreadParentWarnAfterMinutes*time.Minute {
			logger.Warn().Time("pending_since", *state.PendingSince).Msg("a step is held behind an email whose hand-off is still unconfirmed past its timeout")
			if s.campaignLogRepo != nil {
				key := contact.ID.String() + ":" + sequence.ID.String()
				_, _ = s.campaignLogRepo.CreateLogOnce(ctx, &repository.CampaignLogEntry{CampaignID: campaign.ID, EventType: "email_deferred",
					Message:  fmt.Sprintf("The next step for %s is waiting: the email before it has not been confirmed as sent yet.", contactLabel(contact)),
					Metadata: map[string]interface{}{"level": "warn", "code": "THREAD_PARENT_UNCONFIRMED", "contact_id": contact.ID.String(), "sequence_id": sequence.ID.String(), "thread_parent": key}},
					"thread_parent", key, *state.PendingSince)
			}
		}
	default:
		return false
	}
	resumeAt := nextTime
	if derr := s.campaignProgressRepo.DeferStep(ctx, campaign.ID, contact.ID, sequence.ID, now.Add(config.CampaignThreadParentRecheckSeconds*time.Second)); derr != nil {
		logger.Warn().Err(derr).Msg("could not hold the step; the next pass looks again")
		resumeAt = now.Add(config.CampaignThreadParentRecheckSeconds * time.Second)
	}
	if cerr := s.createCampaignTask(ctx, campaign.ID, accountID, resumeAt); cerr != nil {
		logger.Warn().Err(cerr).Msg("could not schedule the next pass after holding a step")
	}
	s.taskRepo.UpdateTaskStatus(ctx, taskID, "completed")
	return true
}

// recordSchedulerFailure writes a campaign-scoped, reviewable failure to the
// activity log so a stalled or retrying step is VISIBLE in the dashboard
// instead of failing silently. metadata.level="error" tints it red in the
// campaign detail (TaskPreview) and the log feed is already realtime-invalidated
// for every teammate. Best-effort and nil-safe — recording a failure must never
// itself break the tick.
func (s *tasksService) recordSchedulerFailure(ctx context.Context, campaignID uuid.UUID, code, message string, cause error) {
	if s.campaignLogRepo == nil {
		return
	}
	ctx, cancel := failurePathContext(ctx)
	defer cancel()
	meta := map[string]interface{}{
		"level": "error",
		"code":  code,
	}
	if cause != nil {
		meta["error"] = cause.Error()
	}
	_ = s.campaignLogRepo.CreateLog(ctx, &repository.CampaignLogEntry{
		CampaignID: campaignID,
		EventType:  "scheduler_failed",
		Message:    message,
		Metadata:   meta,
	})
}

// resolveOptOut is the effective in-body opt-out for a campaign: the
// workspace setting with the campaign's own mode applied. A settings read
// failure falls back to the defaults rather than sending without an opt-out.
func (s *tasksService) resolveOptOut(ctx context.Context, orgID uuid.UUID, campaign *models.Campaign) models.UnsubscribeSettings {
	base := models.DefaultAdvancedOutreachSettings().Unsubscribe
	if s.advanced != nil {
		if settings, xerr := s.advanced.GetOrganizationSettings(ctx, orgID); xerr == nil && settings != nil {
			base = settings.Unsubscribe
		}
	}
	return base.Effective(campaign.UnsubscribeMode)
}

// retryCampaignTickLater hands a failed pass back for another try a minute
// out. Its slot moves with it: a due pending task is fired again every second
// by the in-process dispatcher, and a failure that repeats would run in a loop.
func (s *tasksService) retryCampaignTickLater(ctx context.Context, task *Task) {
	ctx, cancel := failurePathContext(ctx)
	defer cancel()
	// The slot moves first: a pass left pending at its old, due slot is the
	// loop this exists to prevent.
	name := ""
	if task.CloudTaskName != nil {
		name = *task.CloudTaskName
	}
	if err := s.taskRepo.UpdateTaskScheduledAt(ctx, task.ID, time.Now().Add(config.CampaignTickRetrySeconds*time.Second), name); err != nil {
		// Left active, keepChainAfterFailure closes it and starts a fresh pass instead.
		errs.CaptureException(err)
		return
	}
	if err := s.taskRepo.UpdateTaskStatus(ctx, task.ID, "pending"); err != nil {
		errs.CaptureException(err)
	}
}

// failurePathContext outlives the pass's own deadline, which is often what failed it.
func failurePathContext(ctx context.Context) (context.Context, context.CancelFunc) {
	return context.WithTimeout(context.WithoutCancel(ctx), 15*time.Second)
}

// keepChainAfterFailure makes sure a campaign whose pass failed still has a
// next one. A pass handed back for retry is its own next pass; one that ended
// active is closed and followed by a fresh pass: as completed when its email
// was already handed to a worker, whose result then settles the step, and as
// failed otherwise. Runs on its own context, since the failure may have been
// the pass's deadline, and reads the campaign itself, since the pass may have
// failed before it could.
func (s *tasksService) keepChainAfterFailure(rawTaskID string, handedOff bool) {
	ctx, cancel := context.WithTimeout(context.Background(), 15*time.Second)
	defer cancel()
	taskID, err := uuid.Parse(rawTaskID)
	if err != nil {
		return
	}
	rec, gerr := s.taskRepo.GetTask(ctx, taskID)
	if gerr != nil || rec == nil {
		return
	}
	if rec.Status == "active" {
		status := "failed"
		if handedOff {
			status = "completed"
		}
		_ = s.taskRepo.UpdateTaskStatus(ctx, taskID, status)
	}
	ct, terr := s.taskRepo.GetCampaignTask(ctx, taskID)
	if terr != nil || ct == nil || ct.CampaignID == nil {
		return
	}
	campaignID, accountID := *ct.CampaignID, rec.EmailAccountID
	campaign, cerr := s.campaignRepo.GetByID(ctx, campaignID)
	if cerr != nil || campaign == nil || campaign.Status != "active" {
		return
	}
	// A no-op while any pass is pending, the retried one included.
	if err := s.createCampaignTask(ctx, campaignID, accountID, time.Now().Add(config.CampaignTickRetrySeconds*time.Second)); err != nil {
		log.Warn().Err(err).Str("campaign_id", campaignID.String()).Msg("could not schedule the campaign's next pass after a failed one")
	}
}

// variantSelector is the slice of advanced.Service the send path uses to pick copy.
type variantSelector interface {
	SelectVariant(ctx context.Context, organizationID, campaignID, contactID, sequenceID uuid.UUID, subject, bodyHTML, bodyPlain string) (*models.VariantSelection, *errx.Error)
}

// renderedCopy is a step's copy rendered for one contact, with the A/B arm it came from.
type renderedCopy struct {
	Subject, BodyHTML, BodyPlain string
	// Arm is the step split arm drawn, nil when the step ran no split.
	Arm *models.StepABArm
}

// selectAndRender picks the step's copy or an A/B variant from template text, then renders it once.
// resolveLinks resolves form-link markers in the chosen copy, which a variant brings unresolved.
// A nil picker sends the copy as given.
func selectAndRender(ctx context.Context, picker variantSelector, orgID, campaignID, sequenceID uuid.UUID, contact models.Contact, extra TemplateContext, threadSubject, rawSubject, rawBodyHTML, rawBodyPlain string, resolveLinks func(...*string)) (renderedCopy, *errx.Error) {
	var arm *models.StepABArm
	if picker != nil {
		selection, xerr := picker.SelectVariant(ctx, orgID, campaignID, contact.ID, sequenceID, rawSubject, rawBodyHTML, rawBodyPlain)
		if xerr != nil {
			return renderedCopy{}, xerr
		}
		if selection != nil {
			// A threading step's subject belongs to the conversation, so variants vary the body only.
			if threadSubject == "" {
				rawSubject = selection.Subject
			}
			rawBodyHTML, rawBodyPlain = selection.BodyHTML, selection.BodyPlain
			arm = selection.StepArm
		}
	}
	if resolveLinks != nil {
		resolveLinks(&rawSubject, &rawBodyHTML, &rawBodyPlain)
	}
	out := renderedCopy{Arm: arm}
	out.Subject, out.BodyHTML, out.BodyPlain = renderLeadCopy(campaignID, sequenceID, contact, extra, rawSubject, rawBodyHTML, rawBodyPlain)
	if out.BodyPlain == "" && out.BodyHTML != "" {
		out.BodyPlain = ExtractPlainTextFromHTML(out.BodyHTML)
	}
	return out, nil
}
