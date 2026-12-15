// Issue board tools (the `issues` toolset): list_issue_boards,
// create_issue_board, issue_add, issue_list, issue_update, issue_complete,
// issue_delete, issue_states, issue_labels.
//
// Every tool sends one operation to the app's JWT-authenticated
// POST /api/issue-boards route through internal/appapi. That route is the
// authorization gate: it resolves the project from the stored row and checks
// VIEWER (read) or EDITOR (write) before it looks anything up. This layer
// therefore holds no copy of the issue tables and only checks the shape of the
// input, so a malformed call fails without a round trip.
//
// IDENTITY: an issue is `SIP-01` to a person and a uuid to the app. Every issue
// in a result carries `ref` ("SIP-01 (uuid)"). Tools that target one issue take
// `issueId` (the uuid) or `code` (resolved inside the project, so a code also
// needs `boardId` or `projectId`); the route resolves a code to the uuid before
// it writes anything.
//
// "" CLEARS: milestone, startDate, dueDate and parent are optional strings, and
// an empty string means "set to none" because an absent field means "leave it".
package tools

import (
	"context"
	"fmt"
	"regexp"
	"strings"

	"github.com/modelcontextprotocol/go-sdk/mcp"

	"github.com/LizardLiang/liz-whiteboard-mcp/internal/appapi"
	"github.com/LizardLiang/liz-whiteboard-mcp/internal/auth"
	mcperr "github.com/LizardLiang/liz-whiteboard-mcp/internal/errors"
)

// The limits mirror the app's schemas in src/data/schema.ts.
const (
	issueTitleMax     = 500
	issueNotesMax     = 32000
	issueMilestoneMax = 120
	issueStateMax     = 32
	issueLabelMax     = 40
	issueKeyMax       = 5
	issueListMax      = 200
)

var (
	issueDateRe = regexp.MustCompile(`^\d{4}-\d{2}-\d{2}$`)
	issueCodeRe = regexp.MustCompile(`^[A-Za-z][A-Za-z0-9]{1,4}-\d+$`)
	issueKeyRe  = regexp.MustCompile(`^[A-Za-z][A-Za-z0-9]{1,4}$`)
)

// issueCall is the injectable transport; production sends to the app route.
type issueCall func(ctx context.Context, userID string, body map[string]any) (map[string]any, error)

func prodIssueCall() issueCall { return appapi.IssueBoardCall }

type listIssueBoardsInput struct {
	ProjectID string `json:"projectId"`
}

type createIssueBoardInput struct {
	ProjectID string  `json:"projectId"`
	Name      string  `json:"name" jsonschema:"1-255 characters"`
	Key       *string `json:"key,omitempty" jsonschema:"2-5 letters or digits starting with a letter, unique in the project; omit to prefill from the name"`
	FolderID  *string `json:"folderId,omitempty" jsonschema:"Omit for the project root"`
}

type issueAddInput struct {
	BoardID     string   `json:"boardId"`
	Title       string   `json:"title" jsonschema:"1-500 characters"`
	Notes       *string  `json:"notes,omitempty" jsonschema:"Markdown, up to 32000 characters"`
	State       *string  `json:"state,omitempty" jsonschema:"State name or id; omit for the board's default state"`
	Priority    *int     `json:"priority,omitempty" jsonschema:"0 none, 1 urgent, 2 high, 3 medium, 4 low"`
	Milestone   *string  `json:"milestone,omitempty"`
	StartDate   *string  `json:"startDate,omitempty" jsonschema:"YYYY-MM-DD"`
	DueDate     *string  `json:"dueDate,omitempty" jsonschema:"YYYY-MM-DD, not before startDate"`
	Parent      *string  `json:"parent,omitempty" jsonschema:"Parent issue id or code on the same board"`
	Labels      []string `json:"labels,omitempty" jsonschema:"Label names; a name the board lacks is created"`
	SourceLabel *string  `json:"sourceLabel,omitempty" jsonschema:"Who made it, shown on the issue (e.g. the agent name), up to 80 characters"`
}

type issueListInput struct {
	BoardID   *string `json:"boardId,omitempty" jsonschema:"Required to list; with issueId it only narrows"`
	ProjectID *string `json:"projectId,omitempty" jsonschema:"Where to look up a code when boardId is absent"`
	IssueID   *string `json:"issueId,omitempty" jsonschema:"Read this one issue in full, with its notes"`
	Code      *string `json:"code,omitempty" jsonschema:"Read this one issue by code (SIP-01); needs boardId or projectId"`
	Tab       *string `json:"tab,omitempty" jsonschema:"all, active, done or ai (list only)"`
	State     *string `json:"state,omitempty" jsonschema:"State name or id (list only)"`
	Label     *string `json:"label,omitempty" jsonschema:"Label name (list only)"`
	Parent    *string `json:"parent,omitempty" jsonschema:"Only sub-issues of this issue id or code (list only)"`
	Limit     *int    `json:"limit,omitempty" jsonschema:"1-200, default 100 (list only)"`
	Offset    *int    `json:"offset,omitempty" jsonschema:"Skip this many (list only)"`
}

type issueUpdateInput struct {
	IssueID          *string   `json:"issueId,omitempty"`
	Code             *string   `json:"code,omitempty" jsonschema:"SIP-01; needs boardId or projectId"`
	BoardID          *string   `json:"boardId,omitempty"`
	ProjectID        *string   `json:"projectId,omitempty"`
	Title            *string   `json:"title,omitempty" jsonschema:"1-500 characters"`
	Notes            *string   `json:"notes,omitempty" jsonschema:"Replaces the notes"`
	State            *string   `json:"state,omitempty" jsonschema:"State name or id"`
	Priority         *int      `json:"priority,omitempty" jsonschema:"0 none, 1 urgent, 2 high, 3 medium, 4 low"`
	Milestone        *string   `json:"milestone,omitempty" jsonschema:"Empty string clears"`
	StartDate        *string   `json:"startDate,omitempty" jsonschema:"YYYY-MM-DD; empty string clears"`
	DueDate          *string   `json:"dueDate,omitempty" jsonschema:"YYYY-MM-DD; empty string clears"`
	Parent           *string   `json:"parent,omitempty" jsonschema:"Parent issue id or code; empty string makes it top-level"`
	Labels           *[]string `json:"labels,omitempty" jsonschema:"The full label list (names); an empty list clears"`
	ExpectedRevision *int      `json:"expectedRevision,omitempty" jsonschema:"revision from a read; the write is refused if the issue moved on"`
}

type issueCompleteInput struct {
	IssueID   *string `json:"issueId,omitempty"`
	Code      *string `json:"code,omitempty" jsonschema:"SIP-01; needs boardId or projectId"`
	BoardID   *string `json:"boardId,omitempty"`
	ProjectID *string `json:"projectId,omitempty"`
}

type issueDeleteInput struct {
	IssueID      *string `json:"issueId,omitempty"`
	Code         *string `json:"code,omitempty" jsonschema:"SIP-01; needs boardId or projectId"`
	BoardID      *string `json:"boardId,omitempty"`
	ProjectID    *string `json:"projectId,omitempty"`
	ConfirmTitle string  `json:"confirmTitle" jsonschema:"Exact current title; a mismatch deletes nothing"`
}

type issueStatesInput struct {
	Action     string  `json:"action" jsonschema:"list, create, rename or delete"`
	BoardID    *string `json:"boardId,omitempty" jsonschema:"list, create"`
	StateID    *string `json:"stateId,omitempty" jsonschema:"rename, delete"`
	Label      *string `json:"label,omitempty" jsonschema:"create, rename: 1-32 characters"`
	Color      *string `json:"color,omitempty" jsonschema:"create, rename: one of #7aa2f7 #bb9af7 #7dcfff #9ece6a #f7768e #ff9e64 #e0af68 #c678dd #565f89"`
	ReassignTo *string `json:"reassignTo,omitempty" jsonschema:"delete: state id that takes the issues in the deleted state; required when it holds any"`
}

type issueLabelsInput struct {
	Action     string  `json:"action" jsonschema:"list, create, rename or delete"`
	BoardID    *string `json:"boardId,omitempty" jsonschema:"list, create"`
	LabelID    *string `json:"labelId,omitempty" jsonschema:"rename, delete"`
	Name       *string `json:"name,omitempty" jsonschema:"create, rename: 1-40 characters"`
	Color      *string `json:"color,omitempty" jsonschema:"create, rename: one of #7aa2f7 #bb9af7 #7dcfff #9ece6a #f7768e #ff9e64 #e0af68 #c678dd #565f89"`
	ReassignTo *string `json:"reassignTo,omitempty" jsonschema:"delete: label id the issues get instead"`
	Force      *bool   `json:"force,omitempty" jsonschema:"delete: drop the label from the issues that carry it when no reassignTo"`
}

func issueInvalid(field, msg string) *mcperr.McpError {
	return mcperr.NewField(mcperr.ValidationError, msg, field)
}

func optUUID(field string, v *string) *mcperr.McpError {
	if v == nil {
		return nil
	}
	return validateUUID(field, *v)
}

// issueSelector builds the part of a body that names one issue: exactly one of
// issueId and code, and for a code the board or project to look in.
func issueSelector(issueID, code, boardID, projectID *string) (map[string]any, error) {
	for _, f := range []struct {
		name string
		v    *string
	}{{"issueId", issueID}, {"boardId", boardID}, {"projectId", projectID}} {
		if e := optUUID(f.name, f.v); e != nil {
			return nil, e
		}
	}
	if (issueID == nil) == (code == nil) {
		return nil, mcperr.New(mcperr.ValidationError, "Give exactly one of issueId (uuid) or code (like SIP-01).")
	}
	sel := map[string]any{}
	if issueID != nil {
		sel["issueId"] = *issueID
	} else {
		if !issueCodeRe.MatchString(strings.TrimSpace(*code)) {
			return nil, issueInvalid("code", "code must look like SIP-01.")
		}
		if boardID == nil && projectID == nil {
			return nil, issueInvalid("code", "A code needs boardId or projectId to say where to look.")
		}
		sel["code"] = strings.TrimSpace(*code)
	}
	if boardID != nil {
		sel["boardId"] = *boardID
	}
	if projectID != nil {
		sel["projectId"] = *projectID
	}
	return sel, nil
}

func checkPriority(p *int) *mcperr.McpError {
	if p != nil && (*p < 0 || *p > 4) {
		return issueInvalid("priority", "priority must be 0 to 4.")
	}
	return nil
}

// checkDate accepts YYYY-MM-DD; with allowClear an empty string is also fine.
func checkDate(field string, v *string, allowClear bool) *mcperr.McpError {
	if v == nil || (allowClear && *v == "") {
		return nil
	}
	if !issueDateRe.MatchString(*v) {
		return issueInvalid(field, field+" must be YYYY-MM-DD.")
	}
	return nil
}

func checkLabels(labels []string) *mcperr.McpError {
	if len(labels) > 50 {
		return issueInvalid("labels", "At most 50 labels.")
	}
	for _, l := range labels {
		if e := checkLen("labels", strings.TrimSpace(l), 1, issueLabelMax); e != nil {
			return e
		}
	}
	return nil
}

// clearable turns "" into nil (send JSON null) and leaves other text as is.
func clearable(v string) any {
	if v == "" {
		return nil
	}
	return v
}

func buildListIssueBoards(in listIssueBoardsInput) (map[string]any, error) {
	if e := validateUUID("projectId", in.ProjectID); e != nil {
		return nil, e
	}
	return map[string]any{"op": "board_list", "projectId": in.ProjectID}, nil
}

func buildCreateIssueBoard(in createIssueBoardInput) (map[string]any, error) {
	if e := validateUUID("projectId", in.ProjectID); e != nil {
		return nil, e
	}
	if e := checkLen("name", in.Name, 1, canvasBoardNameMaxLength); e != nil {
		return nil, e
	}
	if e := optUUID("folderId", in.FolderID); e != nil {
		return nil, e
	}
	body := map[string]any{"op": "board_create", "projectId": in.ProjectID, "name": in.Name}
	if in.Key != nil {
		if !issueKeyRe.MatchString(strings.TrimSpace(*in.Key)) {
			return nil, issueInvalid("key", fmt.Sprintf("key must be 2-%d letters or digits and start with a letter.", issueKeyMax))
		}
		body["key"] = strings.TrimSpace(*in.Key)
	}
	if in.FolderID != nil {
		body["folderId"] = *in.FolderID
	}
	return body, nil
}

func buildIssueAdd(in issueAddInput) (map[string]any, error) {
	if e := validateUUID("boardId", in.BoardID); e != nil {
		return nil, e
	}
	if e := checkLen("title", strings.TrimSpace(in.Title), 1, issueTitleMax); e != nil {
		return nil, e
	}
	if in.Notes != nil {
		if e := checkMaxLen("notes", *in.Notes, issueNotesMax); e != nil {
			return nil, e
		}
	}
	if e := checkPriority(in.Priority); e != nil {
		return nil, e
	}
	if e := checkDate("startDate", in.StartDate, false); e != nil {
		return nil, e
	}
	if e := checkDate("dueDate", in.DueDate, false); e != nil {
		return nil, e
	}
	if e := checkLabels(in.Labels); e != nil {
		return nil, e
	}
	if in.Milestone != nil {
		if e := checkMaxLen("milestone", *in.Milestone, issueMilestoneMax); e != nil {
			return nil, e
		}
	}
	if in.SourceLabel != nil {
		if e := checkMaxLen("sourceLabel", *in.SourceLabel, 80); e != nil {
			return nil, e
		}
	}
	body := map[string]any{"op": "issue_add", "boardId": in.BoardID, "title": strings.TrimSpace(in.Title)}
	setStr := func(key string, v *string) {
		if v != nil && *v != "" {
			body[key] = *v
		}
	}
	setStr("notes", in.Notes)
	setStr("state", in.State)
	setStr("milestone", in.Milestone)
	setStr("startDate", in.StartDate)
	setStr("dueDate", in.DueDate)
	setStr("parent", in.Parent)
	setStr("sourceLabel", in.SourceLabel)
	if in.Priority != nil {
		body["priority"] = *in.Priority
	}
	if len(in.Labels) > 0 {
		body["labels"] = in.Labels
	}
	return body, nil
}

// buildIssueList returns the one-issue read when issueId or code is given, and
// the board listing otherwise.
func buildIssueList(in issueListInput) (map[string]any, error) {
	if in.IssueID != nil || in.Code != nil {
		sel, err := issueSelector(in.IssueID, in.Code, in.BoardID, in.ProjectID)
		if err != nil {
			return nil, err
		}
		sel["op"] = "issue_get"
		return sel, nil
	}
	if in.BoardID == nil {
		return nil, issueInvalid("boardId", "boardId is required to list a board's issues. To read one issue give issueId or code.")
	}
	if e := validateUUID("boardId", *in.BoardID); e != nil {
		return nil, e
	}
	body := map[string]any{"op": "issue_list", "boardId": *in.BoardID}
	if in.Tab != nil {
		switch *in.Tab {
		case "all", "active", "done", "ai":
			body["tab"] = *in.Tab
		default:
			return nil, issueInvalid("tab", "tab must be all, active, done or ai.")
		}
	}
	if in.State != nil && *in.State != "" {
		body["state"] = *in.State
	}
	if in.Label != nil && *in.Label != "" {
		body["label"] = *in.Label
	}
	if in.Parent != nil && *in.Parent != "" {
		body["parent"] = *in.Parent
	}
	if in.Limit != nil {
		if *in.Limit < 1 || *in.Limit > issueListMax {
			return nil, issueInvalid("limit", fmt.Sprintf("limit must be 1 to %d.", issueListMax))
		}
		body["limit"] = *in.Limit
	}
	if in.Offset != nil {
		if *in.Offset < 0 {
			return nil, issueInvalid("offset", "offset must be 0 or more.")
		}
		body["offset"] = *in.Offset
	}
	return body, nil
}

func buildIssueUpdate(in issueUpdateInput) (map[string]any, error) {
	body, err := issueSelector(in.IssueID, in.Code, in.BoardID, in.ProjectID)
	if err != nil {
		return nil, err
	}
	body["op"] = "issue_update"
	changed := 0
	if in.Title != nil {
		if e := checkLen("title", strings.TrimSpace(*in.Title), 1, issueTitleMax); e != nil {
			return nil, e
		}
		body["title"] = strings.TrimSpace(*in.Title)
		changed++
	}
	if in.Notes != nil {
		if e := checkMaxLen("notes", *in.Notes, issueNotesMax); e != nil {
			return nil, e
		}
		body["notes"] = *in.Notes
		changed++
	}
	if in.State != nil {
		if *in.State == "" {
			return nil, issueInvalid("state", "state cannot be empty.")
		}
		body["state"] = *in.State
		changed++
	}
	if in.Priority != nil {
		if e := checkPriority(in.Priority); e != nil {
			return nil, e
		}
		body["priority"] = *in.Priority
		changed++
	}
	if in.Milestone != nil {
		if e := checkMaxLen("milestone", *in.Milestone, issueMilestoneMax); e != nil {
			return nil, e
		}
		body["milestone"] = clearable(*in.Milestone)
		changed++
	}
	for _, d := range []struct {
		field string
		v     *string
	}{{"startDate", in.StartDate}, {"dueDate", in.DueDate}} {
		if d.v == nil {
			continue
		}
		if e := checkDate(d.field, d.v, true); e != nil {
			return nil, e
		}
		body[d.field] = clearable(*d.v)
		changed++
	}
	if in.Parent != nil {
		body["parent"] = clearable(*in.Parent)
		changed++
	}
	if in.Labels != nil {
		if e := checkLabels(*in.Labels); e != nil {
			return nil, e
		}
		labels := *in.Labels
		if labels == nil {
			labels = []string{}
		}
		body["labels"] = labels
		changed++
	}
	if changed == 0 {
		return nil, mcperr.New(mcperr.ValidationError, "Supply at least one field to change.")
	}
	if in.ExpectedRevision != nil {
		if *in.ExpectedRevision < 0 {
			return nil, issueInvalid("expectedRevision", "expectedRevision must be 0 or more.")
		}
		body["expectedRevision"] = *in.ExpectedRevision
	}
	return body, nil
}

func buildIssueComplete(in issueCompleteInput) (map[string]any, error) {
	body, err := issueSelector(in.IssueID, in.Code, in.BoardID, in.ProjectID)
	if err != nil {
		return nil, err
	}
	body["op"] = "issue_complete"
	return body, nil
}

func buildIssueDelete(in issueDeleteInput) (map[string]any, error) {
	if in.ConfirmTitle == "" {
		return nil, mcperr.NewField(mcperr.ValidationError,
			"confirmTitle is required: pass the issue's exact current title to confirm this delete. "+
				"Read it with issue_list first.", "confirmTitle")
	}
	body, err := issueSelector(in.IssueID, in.Code, in.BoardID, in.ProjectID)
	if err != nil {
		return nil, err
	}
	body["op"] = "issue_delete"
	body["confirmTitle"] = in.ConfirmTitle
	return body, nil
}

func buildIssueStates(in issueStatesInput) (map[string]any, error) {
	switch in.Action {
	case "list", "create":
		if in.BoardID == nil {
			return nil, issueInvalid("boardId", "boardId is required for "+in.Action+".")
		}
		if e := validateUUID("boardId", *in.BoardID); e != nil {
			return nil, e
		}
		if in.Action == "list" {
			return map[string]any{"op": "state_list", "boardId": *in.BoardID}, nil
		}
		if in.Label == nil {
			return nil, issueInvalid("label", "label is required to create a state.")
		}
		if e := checkLen("label", strings.TrimSpace(*in.Label), 1, issueStateMax); e != nil {
			return nil, e
		}
		body := map[string]any{"op": "state_create", "boardId": *in.BoardID, "label": strings.TrimSpace(*in.Label)}
		if in.Color != nil && *in.Color != "" {
			body["color"] = *in.Color
		}
		return body, nil
	case "rename":
		if in.StateID == nil {
			return nil, issueInvalid("stateId", "stateId is required for rename.")
		}
		if e := validateUUID("stateId", *in.StateID); e != nil {
			return nil, e
		}
		body := map[string]any{"op": "state_update", "stateId": *in.StateID}
		if in.Label != nil {
			if e := checkLen("label", strings.TrimSpace(*in.Label), 1, issueStateMax); e != nil {
				return nil, e
			}
			body["label"] = strings.TrimSpace(*in.Label)
		}
		if in.Color != nil && *in.Color != "" {
			body["color"] = *in.Color
		}
		if len(body) == 2 {
			return nil, mcperr.New(mcperr.ValidationError, "Supply label or color to change.")
		}
		return body, nil
	case "delete":
		if in.StateID == nil {
			return nil, issueInvalid("stateId", "stateId is required for delete.")
		}
		if e := validateUUID("stateId", *in.StateID); e != nil {
			return nil, e
		}
		if e := optUUID("reassignTo", in.ReassignTo); e != nil {
			return nil, e
		}
		body := map[string]any{"op": "state_delete", "stateId": *in.StateID}
		if in.ReassignTo != nil {
			body["reassignTo"] = *in.ReassignTo
		}
		return body, nil
	}
	return nil, issueInvalid("action", "action must be list, create, rename or delete.")
}

func buildIssueLabels(in issueLabelsInput) (map[string]any, error) {
	switch in.Action {
	case "list", "create":
		if in.BoardID == nil {
			return nil, issueInvalid("boardId", "boardId is required for "+in.Action+".")
		}
		if e := validateUUID("boardId", *in.BoardID); e != nil {
			return nil, e
		}
		if in.Action == "list" {
			return map[string]any{"op": "label_list", "boardId": *in.BoardID}, nil
		}
		if in.Name == nil {
			return nil, issueInvalid("name", "name is required to create a label.")
		}
		if e := checkLen("name", strings.TrimSpace(*in.Name), 1, issueLabelMax); e != nil {
			return nil, e
		}
		body := map[string]any{"op": "label_create", "boardId": *in.BoardID, "name": strings.TrimSpace(*in.Name)}
		if in.Color != nil && *in.Color != "" {
			body["color"] = *in.Color
		}
		return body, nil
	case "rename":
		if in.LabelID == nil {
			return nil, issueInvalid("labelId", "labelId is required for rename.")
		}
		if e := validateUUID("labelId", *in.LabelID); e != nil {
			return nil, e
		}
		body := map[string]any{"op": "label_update", "labelId": *in.LabelID}
		if in.Name != nil {
			if e := checkLen("name", strings.TrimSpace(*in.Name), 1, issueLabelMax); e != nil {
				return nil, e
			}
			body["name"] = strings.TrimSpace(*in.Name)
		}
		if in.Color != nil && *in.Color != "" {
			body["color"] = *in.Color
		}
		if len(body) == 2 {
			return nil, mcperr.New(mcperr.ValidationError, "Supply name or color to change.")
		}
		return body, nil
	case "delete":
		if in.LabelID == nil {
			return nil, issueInvalid("labelId", "labelId is required for delete.")
		}
		if e := validateUUID("labelId", *in.LabelID); e != nil {
			return nil, e
		}
		if e := optUUID("reassignTo", in.ReassignTo); e != nil {
			return nil, e
		}
		body := map[string]any{"op": "label_delete", "labelId": *in.LabelID}
		if in.ReassignTo != nil {
			body["reassignTo"] = *in.ReassignTo
		}
		if in.Force != nil && *in.Force {
			body["force"] = true
		}
		return body, nil
	}
	return nil, issueInvalid("action", "action must be list, create, rename or delete.")
}

// runIssueTool validates, sends, and shapes the result.
func runIssueTool(ctx context.Context, call issueCall, userID string, body map[string]any, err error) (*mcp.CallToolResult, any, error) {
	if err != nil {
		return fail(err)
	}
	out, err := call(ctx, userID, body)
	if err != nil {
		return fail(err)
	}
	return success(out)
}

// RegisterIssueTools registers the nine issue board tools.
func RegisterIssueTools(s *mcp.Server) {
	call := prodIssueCall()

	mcp.AddTool(s, &mcp.Tool{
		Name:        "list_issue_boards",
		Description: "List the issue boards of a project with their key (the SIP in SIP-01). VIEWER role.",
	}, func(ctx context.Context, _ *mcp.CallToolRequest, in listIssueBoardsInput) (*mcp.CallToolResult, any, error) {
		body, err := buildListIssueBoards(in)
		return runIssueTool(ctx, call, auth.UserID(ctx), body, err)
	})

	mcp.AddTool(s, &mcp.Tool{
		Name:        "create_issue_board",
		Description: "Create an issue board in a project, seeded with six states. Optional key (2-5 characters, unique in the project) becomes the code prefix SIP-01; omit it to prefill from the name. EDITOR role.",
	}, func(ctx context.Context, _ *mcp.CallToolRequest, in createIssueBoardInput) (*mcp.CallToolResult, any, error) {
		body, err := buildCreateIssueBoard(in)
		return runIssueTool(ctx, call, auth.UserID(ctx), body, err)
	})

	mcp.AddTool(s, &mcp.Tool{
		Name:        "issue_add",
		Description: "Add an issue to a board. It is marked as made by AI. Returns it as ref \"SIP-01 (uuid)\". Notes are Markdown. EDITOR role. Guide: get_tool_guide.",
	}, func(ctx context.Context, _ *mcp.CallToolRequest, in issueAddInput) (*mcp.CallToolResult, any, error) {
		body, err := buildIssueAdd(in)
		return runIssueTool(ctx, call, auth.UserID(ctx), body, err)
	})

	mcp.AddTool(s, &mcp.Tool{
		Name:        "issue_list",
		Description: "List a board's issues (boardId, optional tab/state/label/parent filters), or read one issue in full with its notes by issueId or code. Each issue shows as ref \"SIP-01 (uuid)\". VIEWER role.",
	}, func(ctx context.Context, _ *mcp.CallToolRequest, in issueListInput) (*mcp.CallToolResult, any, error) {
		body, err := buildIssueList(in)
		return runIssueTool(ctx, call, auth.UserID(ctx), body, err)
	})

	mcp.AddTool(s, &mcp.Tool{
		Name:        "issue_update",
		Description: "Change fields of one issue, found by issueId or code. Needs at least one field; an empty string clears milestone, dates and parent. expectedRevision guards against a concurrent edit. EDITOR role.",
	}, func(ctx context.Context, _ *mcp.CallToolRequest, in issueUpdateInput) (*mcp.CallToolResult, any, error) {
		body, err := buildIssueUpdate(in)
		return runIssueTool(ctx, call, auth.UserID(ctx), body, err)
	})

	mcp.AddTool(s, &mcp.Tool{
		Name:        "issue_complete",
		Description: "Move one issue (issueId or code) into the board's completed state. EDITOR role.",
	}, func(ctx context.Context, _ *mcp.CallToolRequest, in issueCompleteInput) (*mcp.CallToolResult, any, error) {
		body, err := buildIssueComplete(in)
		return runIssueTool(ctx, call, auth.UserID(ctx), body, err)
	})

	mcp.AddTool(s, &mcp.Tool{
		Name:        "issue_delete",
		Description: "Permanently delete one issue (issueId or code). Its sub-issues become top-level. confirmTitle must equal the exact title (see issue_list). EDITOR role.",
	}, func(ctx context.Context, _ *mcp.CallToolRequest, in issueDeleteInput) (*mcp.CallToolResult, any, error) {
		body, err := buildIssueDelete(in)
		return runIssueTool(ctx, call, auth.UserID(ctx), body, err)
	})

	mcp.AddTool(s, &mcp.Tool{
		Name:        "issue_states",
		Description: "List, create, rename or delete a board's states (action). Deleting a state that holds issues needs reassignTo. The default and completed states cannot be deleted. list: VIEWER; others: EDITOR.",
	}, func(ctx context.Context, _ *mcp.CallToolRequest, in issueStatesInput) (*mcp.CallToolResult, any, error) {
		body, err := buildIssueStates(in)
		return runIssueTool(ctx, call, auth.UserID(ctx), body, err)
	})

	mcp.AddTool(s, &mcp.Tool{
		Name:        "issue_labels",
		Description: "List, create, rename or delete a board's labels (action). Deleting a label that issues carry needs reassignTo or force. list: VIEWER; others: EDITOR.",
	}, func(ctx context.Context, _ *mcp.CallToolRequest, in issueLabelsInput) (*mcp.CallToolResult, any, error) {
		body, err := buildIssueLabels(in)
		return runIssueTool(ctx, call, auth.UserID(ctx), body, err)
	})
}
