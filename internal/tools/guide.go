package tools

import (
	"context"
	"fmt"
	"strings"

	"github.com/modelcontextprotocol/go-sdk/mcp"
)

// toolGuides holds the long how-to text that tool descriptions leave out. The
// key is the tool name. Descriptions that depend on a guide end with
// "Guide: get_tool_guide."
var toolGuides = map[string]string{
	"batch_schema_update": "batch_schema_update creates many things in one call.\n" +
		"- Order: tables first (each may carry inline columns), then addColumns (columns for existing tables), then addRelations.\n" +
		"- Non-atomic: every item is tried on its own. The result splits into created and failed; items that succeeded stay.\n" +
		"- Relations may name a table or column made in this same batch (sourceTableName, sourceColumnName, targetTableName, targetColumnName) instead of a UUID. Table names must be unique within the batch for this to resolve.\n" +
		"- Limits: at most 50 tables, 500 addColumns and 200 addRelations. At least one of tables, addColumns, addRelations must be non-empty.\n" +
		"- Use list_data_types and list_cardinalities for valid dataType and cardinality values.",

	"create_table_reference": "A reference node shows a table that lives on ANOTHER whiteboard of the same project.\n" +
		"1. list_whiteboards finds the source board.\n" +
		"2. get_board on the source board gives the table and column UUIDs. get_schema_summary omits UUIDs and cannot supply them.\n" +
		"3. create_table_reference names the source board, the table, and 1 to 100 columns to expose.\n" +
		"Each exposed column becomes a connectable handle that create_relationship can target. Without positionX and positionY the first browser client places the node. Needs the EDITOR role or higher.",

	"create_canvas_element": "Canvas boards are freeform FigJam-style boards. They are not ER whiteboards.\n" +
		"- kind is rectangle, ellipse, diamond, triangle, or text.\n" +
		"- The new element goes on top of the board automatically.\n" +
		"- style keys: fill, stroke, strokeWidth (0-64), fontSize (1-512), color, cornerRadius (0-512), textAlign (left, center, right), verticalAlign (top, middle, bottom). Omitted keys use the engine defaults.\n" +
		"- Use create_canvas_connector for lines, create_canvas_table for grids. For ER tables use create_table.",

	"update_canvas_element": "Supply canvasBoardId, elementId, and at least one field to change.\n" +
		"- zIndex sets paint order: a higher value draws on top.\n" +
		"- style is written whole: omitted style keys reset to the engine defaults. Send the full style you want.\n" +
		"- text: an empty string clears the label.\n" +
		"- For a table element, width and height are ignored. Use edit_canvas_table to change its grid.\n" +
		"- To change a connector use update_canvas_connector.",

	"add_canvas_image": "add_canvas_image puts a picture on a canvas board. The tool needs the EDITOR role on the board's project.\n" +
		"- Give exactly one of url, base64 or uploadId.\n" +
		"- uploadId (for a local file): 3 steps. (1) create_canvas_image_upload {canvasBoardId} returns uploadId, uploadUrl and expiresAt. (2) Send the file with an HTTP PUT, for example: curl -T image.webp <uploadUrl>. A 204 answer means the server holds the file. Do step 2 within 2 minutes of step 1. (3) add_canvas_image with that uploadId and the same canvasBoardId. The file bytes never pass through the model.\n" +
		"- An uploadId works once, only for the same user and board. An upload with no file expires 2 minutes after step 1. Once the file is sent, step 3 must follow within 10 minutes of the PUT. A second PUT to the same uploadUrl is refused. If add_canvas_image fails after it took the file, the upload is used: repeat all 3 steps.\n" +
		"- url: an http or https address the server can reach from the internet. Private, LAN and loopback addresses are refused. At most 3 redirects, 20 seconds, 10 MB.\n" +
		"- base64: raw base64 or a data:image/...;base64, URL. At most 10 MB once decoded. For a file on disk prefer uploadId: typing 20-60K characters of base64 breaks on one wrong character.\n" +
		"- Formats: PNG, JPEG, WebP, GIF. The type is read from the bytes. SVG is refused. The app re-draws every image, so metadata and hidden data do not survive. A GIF board shows its first frame.\n" +
		"- positionX and positionY default to 0. width sets the element width and the height follows the image aspect. Without width the element has the natural size, scaled down so the longest side is at most 800.\n" +
		"- Images wider or taller than 20000 px are refused.\n" +
		"- update_canvas_element can move or resize an image, but it does not keep the aspect: send width and height together in the right ratio.\n" +
		"- create_canvas_element does not accept kind image.",

	"create_canvas_image_upload": "create_canvas_image_upload is step 1 of adding a local image file to a canvas board. The tool needs the EDITOR role on the board's project.\n" +
		"- It returns uploadId, uploadUrl and expiresAt (2 minutes: the time to send the file).\n" +
		"- Step 2: send the file with an HTTP PUT to uploadUrl, for example: curl -T image.webp <uploadUrl>. The URL itself is the credential: do not share it. The answer is 204 on success, 400 if the body is empty or cannot be read, 413 over 10 MB, 409 if a file was already sent, 404 if the URL is unknown, expired or used, 503 if the server holds too many files right now, yours or everyone's (the body says which; add the files you have sent, or retry in a minute). Once the file is sent, add_canvas_image has 10 minutes to take it.\n" +
		"- Step 3: call add_canvas_image with the uploadId, the same canvasBoardId, and the position and width you want.\n" +
		"- Each upload takes one file and is used once. Each user can hold 8 uploads at once, and about 4 large files (40 MB, counting each file still being sent as 10 MB); finish them or let them expire if the server refuses a new one.\n" +
		"- Formats and limits are those of add_canvas_image.",

	"issue_add": "Issue boards track work as issues. Tools: list_issue_boards, create_issue_board, issue_add, issue_list, issue_update, issue_complete, issue_delete, issue_states, issue_labels.\n" +
		"- Identity: a person says SIP-01, the app keys the issue by uuid. Every issue in a result has ref \"SIP-01 (uuid)\". Tools that target one issue take issueId (uuid) or code (SIP-01, case and zero padding ignored). A code also needs boardId or projectId, because codes are unique per project only. Writes resolve to the uuid first.\n" +
		"- Read one issue with issue_list {issueId} or {code, boardId}. The list form (boardId, optional tab all/active/done/ai, state, label, parent, limit, offset) leaves out the notes.\n" +
		"- issue_add: state is a state name or id (default: the board's default state). labels are names; a name the board lacks is created. parent is an issue id or code on the same board. priority 0 none, 1 urgent, 2 high, 3 medium, 4 low. Dates are YYYY-MM-DD; dueDate is not before startDate. Issues made here are marked as AI; sourceLabel names the agent.\n" +
		"- issue_update: send only the fields to change. An empty string clears milestone, startDate, dueDate and parent. labels replaces the whole list. Pass expectedRevision (the revision from a read) to refuse the write when someone else edited first.\n" +
		"- issue_complete moves the issue into the board's completed state. issue_delete needs confirmTitle, the exact title; sub-issues become top-level.\n" +
		"- issue_states and issue_labels take an action: list, create, rename, delete. Deleting a state that holds issues needs reassignTo. The default and completed states cannot be deleted. Deleting a label that issues carry needs reassignTo or force.\n" +
		"- create_issue_board: key is 2-5 letters or digits starting with a letter, unique in the project. Without it the key is the first 3 letters and digits of the name (an I is put in front when it would start with a digit). Codes widen with the board: SIP-01 to SIP-99, then SIP-001.\n" +
		"- Roles: VIEWER reads, EDITOR writes.",

	"create_canvas_connector": "A connector joins two ends. Each end is EITHER attached to an element (sourceElementId, targetElementId) OR pinned to a free board coordinate (sourcePoint, targetPoint). Supply exactly one form per end.\n" +
		"- A connector cannot join an element to itself.\n" +
		"- routing is straight, elbow, or curved. curvature (-2 to 2) adds an optional bow.\n" +
		"- The path is derived from the endpoints live, so the line follows the elements when they move.\n" +
		"- For ER foreign keys use create_relationship.",

	"create_canvas_table": "create_canvas_table makes a grid on a canvas board (not an ER table).\n" +
		"- rows x columns is at most 500 cells.\n" +
		"- cells is row-major: cells[row][column]. It may be shorter than the grid, never longer. Each text is at most 5000 characters.\n" +
		"- The first row is a bold header unless headerRow is false.\n" +
		"- columnWidths has one entry per column, at least 40 each; the default is 120.\n" +
		"- Rows grow to fit their text.\n" +
		"- The result has the element plus rowIds and columnIds in order. Change the table afterwards with edit_canvas_table.",

	"edit_canvas_table": "edit_canvas_table applies an ordered list of changes (1 to 200) to one table.\n" +
		"Change types and their fields (send only the fields the type uses):\n" +
		"- setText {row, column, text}\n" +
		"- insertRow {at}: at runs 0 to the row count; the row count appends\n" +
		"- removeRow {row}; insertColumn {at}; removeColumn {column}\n" +
		"- resizeRow {row, height}: height >= 24; resizeColumn {column, width}: width >= 40\n" +
		"- setHeaderRow {on}\n" +
		"- setFill {fromRow, fromColumn, toRow, toColumn, fill}: fill is required; any CSS colour; null or an empty string clears it\n" +
		"- setAlign {fromRow, fromColumn, toRow, toColumn, align}: align is left, center, or right\n" +
		"Rules:\n" +
		"- Text is at most 5000 characters. Rows and columns are numbered from 0 and renumber after each insert or remove.\n" +
		"- setText grows the row to fit the text, counting header text as bold. It never shrinks a row; use resizeRow.\n" +
		"- The list stops at the first refused change and reports applied, failed and skipped. Earlier changes stay applied.\n" +
		"- If the connection drops mid-change, the server re-reads the table. A change that landed counts as applied; otherwise it is failed. A failure with code CONNECTION_ERROR means the outcome is unknown: re-read the table before you retry.",
}

type toolGuideInput struct {
	Tool string `json:"tool,omitempty" jsonschema:"Tool name; omit to list the tools that have a guide"`
}

// RegisterGuideTools registers get_tool_guide.
func RegisterGuideTools(s *mcp.Server) {
	mcp.AddTool(s, &mcp.Tool{
		Name:        "get_tool_guide",
		Description: "Get the long how-to for one tool (rules, limits, examples). Without a tool name, list the tools that have a guide. Read-only.",
	}, func(_ context.Context, _ *mcp.CallToolRequest, in toolGuideInput) (*mcp.CallToolResult, any, error) {
		name := strings.TrimSpace(in.Tool)
		names := sortedKeys(toolGuides)
		if name == "" {
			return text("Tools with a guide: " + strings.Join(names, ", "))
		}
		guide, ok := toolGuides[name]
		if !ok {
			return validationError(fmt.Sprintf("No guide for %q. Tools with a guide: %s.", name, strings.Join(names, ", ")), "tool")
		}
		return text(guide)
	})
}
