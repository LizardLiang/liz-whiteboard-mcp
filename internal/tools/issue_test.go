package tools

import (
	"context"
	"strings"
	"testing"

	"github.com/stretchr/testify/assert"
	"github.com/stretchr/testify/require"

	mcperr "github.com/LizardLiang/liz-whiteboard-mcp/internal/errors"
)

const (
	issueTestBoardID   = "11111111-2222-4333-8444-555555555555"
	issueTestProjectID = "aaaaaaaa-bbbb-4ccc-8ddd-eeeeeeeeeeee"
	issueTestIssueID   = "99999999-8888-4777-8666-555555555555"
)

func requireValidation(t *testing.T, err error, contains string) {
	t.Helper()
	var me *mcperr.McpError
	require.ErrorAs(t, err, &me)
	assert.Equal(t, mcperr.ValidationError, me.Code)
	assert.Contains(t, me.Message, contains)
}

// The agent prompt the app copies tells an agent to call issue_list with
// boardId and issueId; that call reads the one issue.
func TestIssueList_BoardIDWithIssueIDReadsOneIssue(t *testing.T) {
	body, err := buildIssueList(issueListInput{BoardID: sp(issueTestBoardID), IssueID: sp(issueTestIssueID)})
	require.NoError(t, err)
	assert.Equal(t, "issue_get", body["op"])
	assert.Equal(t, issueTestIssueID, body["issueId"])
	assert.Equal(t, issueTestBoardID, body["boardId"])
}

func TestIssueList_CodeNeedsABoardOrProject(t *testing.T) {
	_, err := buildIssueList(issueListInput{Code: sp("SIP-01")})
	requireValidation(t, err, "boardId or projectId")

	body, err := buildIssueList(issueListInput{Code: sp(" sip-1 "), ProjectID: sp(issueTestProjectID)})
	require.NoError(t, err)
	assert.Equal(t, "issue_get", body["op"])
	assert.Equal(t, "sip-1", body["code"])
	assert.Equal(t, issueTestProjectID, body["projectId"])
}

func TestIssueList_ListsABoardWithFilters(t *testing.T) {
	body, err := buildIssueList(issueListInput{
		BoardID: sp(issueTestBoardID), Tab: sp("active"), State: sp("Todo"), Limit: ip(10), Offset: ip(5),
	})
	require.NoError(t, err)
	assert.Equal(t, map[string]any{
		"op": "issue_list", "boardId": issueTestBoardID, "tab": "active", "state": "Todo", "limit": 10, "offset": 5,
	}, body)

	_, err = buildIssueList(issueListInput{})
	requireValidation(t, err, "boardId is required")
	_, err = buildIssueList(issueListInput{BoardID: sp(issueTestBoardID), Tab: sp("open")})
	requireValidation(t, err, "tab must be")
	_, err = buildIssueList(issueListInput{BoardID: sp(issueTestBoardID), Limit: ip(201)})
	requireValidation(t, err, "limit must be")
}

func TestIssueSelector_NeedsExactlyOneOfIssueIDAndCode(t *testing.T) {
	_, err := buildIssueComplete(issueCompleteInput{})
	requireValidation(t, err, "exactly one of issueId")
	_, err = buildIssueComplete(issueCompleteInput{IssueID: sp(issueTestIssueID), Code: sp("SIP-01"), BoardID: sp(issueTestBoardID)})
	requireValidation(t, err, "exactly one of issueId")
	_, err = buildIssueComplete(issueCompleteInput{IssueID: sp("nope")})
	requireValidation(t, err, "Invalid uuid")
	_, err = buildIssueComplete(issueCompleteInput{Code: sp("SIP"), BoardID: sp(issueTestBoardID)})
	requireValidation(t, err, "like SIP-01")

	body, err := buildIssueComplete(issueCompleteInput{IssueID: sp(issueTestIssueID)})
	require.NoError(t, err)
	assert.Equal(t, map[string]any{"op": "issue_complete", "issueId": issueTestIssueID}, body)
}

func TestIssueAdd_ValidatesAndBuilds(t *testing.T) {
	body, err := buildIssueAdd(issueAddInput{
		BoardID: issueTestBoardID, Title: "  Fix login ", Notes: sp("steps"), State: sp("Todo"), Priority: ip(2),
		DueDate: sp("2026-12-31"), Labels: []string{"bug"}, SourceLabel: sp("Claude Code"),
	})
	require.NoError(t, err)
	assert.Equal(t, "issue_add", body["op"])
	assert.Equal(t, "Fix login", body["title"])
	assert.Equal(t, 2, body["priority"])
	assert.Equal(t, []string{"bug"}, body["labels"])
	assert.NotContains(t, body, "milestone")

	bad := []struct {
		in   issueAddInput
		want string
	}{
		{issueAddInput{BoardID: "x", Title: "t"}, "Invalid uuid"},
		{issueAddInput{BoardID: issueTestBoardID, Title: "  "}, "title"},
		{issueAddInput{BoardID: issueTestBoardID, Title: strings.Repeat("x", 501)}, "title"},
		{issueAddInput{BoardID: issueTestBoardID, Title: "t", Priority: ip(5)}, "priority"},
		{issueAddInput{BoardID: issueTestBoardID, Title: "t", DueDate: sp("12/31/2026")}, "YYYY-MM-DD"},
		{issueAddInput{BoardID: issueTestBoardID, Title: "t", Labels: []string{""}}, "labels"},
	}
	for _, c := range bad {
		_, err := buildIssueAdd(c.in)
		requireValidation(t, err, c.want)
	}
}

func TestIssueUpdate_EmptyStringClearsAndAbsentLeaves(t *testing.T) {
	body, err := buildIssueUpdate(issueUpdateInput{
		Code: sp("SIP-02"), BoardID: sp(issueTestBoardID),
		Milestone: sp(""), DueDate: sp(""), Parent: sp(""), Priority: ip(0),
		Labels: &[]string{}, ExpectedRevision: ip(3),
	})
	require.NoError(t, err)
	for _, k := range []string{"milestone", "dueDate", "parent"} {
		v, present := body[k]
		assert.True(t, present, k)
		assert.Nil(t, v, k)
	}
	assert.NotContains(t, body, "startDate")
	assert.NotContains(t, body, "title")
	assert.Equal(t, 0, body["priority"])
	assert.Equal(t, []string{}, body["labels"])
	assert.Equal(t, 3, body["expectedRevision"])
}

func TestIssueUpdate_NeedsAField(t *testing.T) {
	_, err := buildIssueUpdate(issueUpdateInput{IssueID: sp(issueTestIssueID)})
	requireValidation(t, err, "at least one field")
	_, err = buildIssueUpdate(issueUpdateInput{IssueID: sp(issueTestIssueID), ExpectedRevision: ip(1)})
	requireValidation(t, err, "at least one field")
	_, err = buildIssueUpdate(issueUpdateInput{IssueID: sp(issueTestIssueID), Title: sp(" ")})
	requireValidation(t, err, "title")
}

func TestIssueDelete_RequiresConfirmTitleBeforeAnyCall(t *testing.T) {
	_, err := buildIssueDelete(issueDeleteInput{IssueID: sp(issueTestIssueID)})
	requireValidation(t, err, "confirmTitle is required")

	body, err := buildIssueDelete(issueDeleteInput{IssueID: sp(issueTestIssueID), ConfirmTitle: "Fix login"})
	require.NoError(t, err)
	assert.Equal(t, "Fix login", body["confirmTitle"])
}

func TestCreateIssueBoard_KeyIsOptionalAndChecked(t *testing.T) {
	body, err := buildCreateIssueBoard(createIssueBoardInput{ProjectID: issueTestProjectID, Name: "Sippos ERP"})
	require.NoError(t, err)
	assert.Equal(t, map[string]any{"op": "board_create", "projectId": issueTestProjectID, "name": "Sippos ERP"}, body)

	body, err = buildCreateIssueBoard(createIssueBoardInput{ProjectID: issueTestProjectID, Name: "x", Key: sp("erp")})
	require.NoError(t, err)
	assert.Equal(t, "erp", body["key"])

	for _, key := range []string{"E", "TOOLONG", "1AB", "A-B"} {
		_, err = buildCreateIssueBoard(createIssueBoardInput{ProjectID: issueTestProjectID, Name: "x", Key: sp(key)})
		requireValidation(t, err, "key must be")
	}
}

func TestIssueStatesAndLabels_ActionsBuildTheRightOps(t *testing.T) {
	stateID := issueTestIssueID
	body, err := buildIssueStates(issueStatesInput{Action: "list", BoardID: sp(issueTestBoardID)})
	require.NoError(t, err)
	assert.Equal(t, "state_list", body["op"])

	body, err = buildIssueStates(issueStatesInput{Action: "delete", StateID: sp(stateID), ReassignTo: sp(issueTestBoardID)})
	require.NoError(t, err)
	assert.Equal(t, map[string]any{"op": "state_delete", "stateId": stateID, "reassignTo": issueTestBoardID}, body)

	_, err = buildIssueStates(issueStatesInput{Action: "rename", StateID: sp(stateID)})
	requireValidation(t, err, "label or color")
	_, err = buildIssueStates(issueStatesInput{Action: "create", BoardID: sp(issueTestBoardID)})
	requireValidation(t, err, "label is required")
	_, err = buildIssueStates(issueStatesInput{Action: "explode"})
	requireValidation(t, err, "action must be")

	body, err = buildIssueLabels(issueLabelsInput{Action: "delete", LabelID: sp(stateID), Force: func() *bool { b := true; return &b }()})
	require.NoError(t, err)
	assert.Equal(t, map[string]any{"op": "label_delete", "labelId": stateID, "force": true}, body)

	_, err = buildIssueLabels(issueLabelsInput{Action: "create", BoardID: sp(issueTestBoardID)})
	requireValidation(t, err, "name is required")
}

func TestRunIssueTool_ValidationFailureNeverCallsTheApp(t *testing.T) {
	called := false
	call := func(context.Context, string, map[string]any) (map[string]any, error) {
		called = true
		return map[string]any{}, nil
	}
	_, err := buildIssueDelete(issueDeleteInput{IssueID: sp(issueTestIssueID)})
	res, _, _ := runIssueTool(context.Background(), call, "u", nil, err)
	assert.True(t, res.IsError)
	assert.False(t, called)

	body, err := buildIssueComplete(issueCompleteInput{IssueID: sp(issueTestIssueID)})
	res, _, _ = runIssueTool(context.Background(), call, "u", body, err)
	assert.False(t, res.IsError)
	assert.True(t, called)
}
