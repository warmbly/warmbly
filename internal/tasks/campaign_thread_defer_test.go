package tasks

import (
	"context"
	"testing"
	"time"

	"github.com/google/uuid"

	"github.com/warmbly/warmbly/internal/app/cipher"
	"github.com/warmbly/warmbly/internal/errx"
	"github.com/warmbly/warmbly/internal/models"
	"github.com/warmbly/warmbly/internal/repository"
	"github.com/warmbly/warmbly/internal/scheduler"
	"github.com/warmbly/warmbly/internal/tasks/proto"
	"github.com/warmbly/warmbly/internal/tasksched"
)

type threadDeferTaskRepo struct {
	repository.TaskRepository
	task      *Task
	status    string
	campaign  *CampaignTask
	scheduled []time.Time
}

func (r *threadDeferTaskRepo) GetTask(context.Context, uuid.UUID) (*Task, error) {
	cp := *r.task
	return &cp, nil
}

func (r *threadDeferTaskRepo) GetCampaignTask(context.Context, uuid.UUID) (*CampaignTask, error) {
	cp := *r.campaign
	return &cp, nil
}

func (r *threadDeferTaskRepo) UpdateTaskStatus(_ context.Context, _ uuid.UUID, status string) error {
	r.status = status
	return nil
}

func (r *threadDeferTaskRepo) UpdateTaskStatusWithLock(_ context.Context, _ uuid.UUID, status string) error {
	r.status = status
	return nil
}

func (r *threadDeferTaskRepo) UpdateCampaignTaskTracking(context.Context, uuid.UUID, uuid.UUID, uuid.UUID) error {
	return nil
}

func (r *threadDeferTaskRepo) UpdateTaskEmailAccount(context.Context, uuid.UUID, uuid.UUID) error {
	return nil
}

func (r *threadDeferTaskRepo) UpdateTaskReplyTo(context.Context, uuid.UUID, string) error {
	return nil
}

func (r *threadDeferTaskRepo) UpdateCampaignTaskSubject(context.Context, uuid.UUID, string) error {
	return nil
}

func (r *threadDeferTaskRepo) RecordTaskFailure(context.Context, uuid.UUID, string, string) error {
	return nil
}

func (r *threadDeferTaskRepo) CreateTaskWithLock(_ context.Context, _ *Task, _ *CampaignTask) (bool, error) {
	return true, nil
}

func (r *threadDeferTaskRepo) UpdateTaskScheduledAt(_ context.Context, _ uuid.UUID, at time.Time, _ string) error {
	r.scheduled = append(r.scheduled, at)
	return nil
}

func (r *threadDeferTaskRepo) DeleteTask(context.Context, uuid.UUID) error { return nil }

func (r *threadDeferTaskRepo) GetSendAdmission(context.Context, uuid.UUID, uuid.UUID, models.InboxProvider, time.Time) (*repository.SendAdmission, error) {
	return &repository.SendAdmission{Allowed: true}, nil
}

func (r *threadDeferTaskRepo) ApplySendResult(context.Context, models.SendEmailResult, func(context.Context) error) error {
	return nil
}

type threadDeferScheduler struct {
	scheduler.SchedulerService
	next time.Time
	pair repository.ContactSequencePair
	acct uuid.UUID
}

func (s threadDeferScheduler) CalculateNextCampaignTime(context.Context, uuid.UUID) (time.Time, *repository.ContactSequencePair, uuid.UUID, error) {
	pair := s.pair
	return s.next, &pair, s.acct, nil
}

type threadDeferCampaigns struct {
	repository.CampaignRepository
	campaign *models.Campaign
	sequence *models.Sequence
}

func (c threadDeferCampaigns) GetByID(context.Context, uuid.UUID) (*models.Campaign, error) {
	return c.campaign, nil
}

func (c threadDeferCampaigns) GetSequenceByID(context.Context, uuid.UUID) (*models.Sequence, error) {
	return c.sequence, nil
}

func (c threadDeferCampaigns) AdvanceCampaignSender(context.Context, uuid.UUID, uuid.UUID) error {
	return nil
}

func (c threadDeferCampaigns) ClearIdle(context.Context, uuid.UUID) error { return nil }

type threadDeferProgress struct {
	repository.CampaignProgressRepository
	parent     *repository.ThreadParent
	deferredAt time.Time
	reserved   bool
	sent       bool
}

func (p *threadDeferProgress) GetCampaignProgress(context.Context, uuid.UUID) (*repository.CampaignProgress, error) {
	return nil, nil
}

func (p *threadDeferProgress) GetLeadHold(context.Context, uuid.UUID, uuid.UUID) (*models.LeadHold, error) {
	return nil, nil
}

func (p *threadDeferProgress) BouncedCopyAddresses(context.Context, uuid.UUID, []string) (map[string]bool, error) {
	return map[string]bool{}, nil
}

func (p *threadDeferProgress) ListLeadCC(context.Context, uuid.UUID, uuid.UUID) ([]models.CampaignLeadCC, error) {
	return nil, nil
}

func (p *threadDeferProgress) ThreadParentForLead(context.Context, uuid.UUID, uuid.UUID) (*repository.ThreadParent, error) {
	return p.parent, nil
}

func (p *threadDeferProgress) ReserveSend(context.Context, uuid.UUID, uuid.UUID, uuid.UUID, uuid.UUID, uuid.UUID, bool, *models.StepABArm, models.SendTracking) (bool, error) {
	p.reserved = true
	return true, nil
}

func (p *threadDeferProgress) RecordEmailSent(context.Context, uuid.UUID, uuid.UUID, uuid.UUID) error {
	p.sent = true
	return nil
}

func (p *threadDeferProgress) DeferStep(_ context.Context, _ uuid.UUID, _ uuid.UUID, _ uuid.UUID, at time.Time) error {
	p.deferredAt = at
	return nil
}

type threadDeferContacts struct {
	repository.ContactRepository
	contact *models.Contact
}

func (c threadDeferContacts) GetByID(context.Context, uuid.UUID) (*models.Contact, *errx.Error) {
	return c.contact, nil
}

type threadDeferEmails struct {
	repository.EmailRepository
	account *models.Email
}

func (e threadDeferEmails) GetByID(context.Context, uuid.UUID) (*models.Email, *errx.Error) {
	return e.account, nil
}

type threadDeferCipher struct{}

func (threadDeferCipher) Cipher(context.Context, uuid.UUID) (*cipher.Cipher, error) { return nil, nil }

type threadDeferSender struct{ messages []EmailMessage }

func (s *threadDeferSender) Send(_ context.Context, _ uuid.UUID, msg EmailMessage, _ models.Email) error {
	s.messages = append(s.messages, msg)
	return nil
}

type threadDeferQueue struct{ tasksched.Scheduler }

func (threadDeferQueue) CreateTask(context.Context, *proto.ProcessTask, time.Time) (string, error) {
	return "", nil
}

func (threadDeferQueue) DeleteTask(context.Context, string) error { return nil }

// A follow-up configured to reply in the thread must not be sent as a new
// conversation while the parent step has no confirmed Message-ID. It is held
// back via DeferStep (routing passes the contact over) and the pass moves on.
func TestThreadedFollowUpWithoutConfirmedParentDefers(t *testing.T) {
	orgID := uuid.New()
	now := time.Now().UTC()
	campaign := &models.Campaign{ID: uuid.New(), UserID: "user-1", OrganizationID: &orgID, Status: "active"}
	contact := &models.Contact{ID: uuid.New(), Email: "ana@example.com"}
	sequence := &models.Sequence{
		ID:          uuid.New(),
		Kind:        "email",
		ThreadReply: true,
		Subject:     "Following up",
		BodyHTML:    "<p>Just following up.</p>",
		BodyPlain:   "Just following up.",
	}
	account := &models.Email{ID: uuid.New(), OrganizationID: &orgID, Email: "sender@example.com"}
	task := &Task{ID: uuid.New(), TaskType: "campaign", EmailAccountID: account.ID, Status: "pending"}

	repo := &threadDeferTaskRepo{task: task, campaign: &CampaignTask{TaskID: task.ID, CampaignID: &campaign.ID}}
	progress := &threadDeferProgress{parent: &repository.ThreadParent{Pending: true, PendingSince: now.Add(-45 * time.Minute)}}
	sender := &threadDeferSender{}
	svc := &tasksService{
		tasksClient:          threadDeferQueue{},
		scheduler:            threadDeferScheduler{next: now, pair: repository.ContactSequencePair{ContactID: contact.ID, SequenceID: sequence.ID}, acct: account.ID},
		cipherService:        threadDeferCipher{},
		emailSender:          sender,
		taskRepo:             repo,
		campaignProgressRepo: progress,
		emailRepo:            threadDeferEmails{account: account},
		campaignRepo:         threadDeferCampaigns{campaign: campaign, sequence: sequence},
		contactRepo:          threadDeferContacts{contact: contact},
	}

	if xerr := svc.HandleCampaignTask(&proto.ProcessTask{TaskId: task.ID.String()}); xerr != nil {
		t.Fatalf("HandleCampaignTask: %v", xerr)
	}
	if len(sender.messages) != 0 {
		t.Fatalf("sent %d message(s), first In-Reply-To=%q; want no send while the parent has no Message-ID", len(sender.messages), sender.messages[0].InReplyTo)
	}
	if progress.reserved {
		t.Fatal("the step was reserved; a deferred follow-up must not take the mailbox's send slot")
	}
	if progress.deferredAt.IsZero() || !progress.deferredAt.After(now) {
		t.Fatalf("DeferStep at %v, want a future re-check", progress.deferredAt)
	}
	if repo.status != "completed" {
		t.Fatalf("task status %q, want completed", repo.status)
	}
}
