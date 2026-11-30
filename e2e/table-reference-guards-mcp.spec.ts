// e2e/table-reference-guards-mcp.spec.ts
// Gate for the reference-node rules, over the real wire, against the
// production app image (the compose stack runs NODE_ENV=production).
//
// 1. A column cannot be added to a reference node. create_column and
//    batch_schema_update.addColumns both come back refused, and the refusal
//    names the reason. The production error filter forwards only known texts,
//    so this is the only place the exact message can be checked end to end.
// 2. A relationship between two reference nodes is accepted, and so is one
//    from a reference node to itself (a self-referencing FK such as
//    ParentId -> Id).
// 3. update_table_reference counts a relationship whose two ends are both
//    dropped stubs once, not once per stub.
import { expect, test } from "@playwright/test";
import { EDITOR_STORAGE_STATE } from "./global-setup";
import { McpClient } from "./mcp-client";
import { mintAccessToken } from "./oauth";

test.describe.configure({ mode: "serial" });

const REFUSAL =
  "Cannot add a column to a table reference. Add it on the source table.";

interface ColumnRow {
  id: string;
  name: string;
  sourceColumnId?: string | null;
}
interface TableRow {
  id: string;
  name: string;
  columns?: Array<ColumnRow>;
}
interface ReferenceRow {
  table: { id: string; name: string };
  columns?: Array<ColumnRow>;
}

let agent: McpClient;
const S: Record<string, string> = {};

function columnId(table: TableRow, name: string): string {
  const column = table.columns?.find((c) => c.name === name);
  if (!column) throw new Error(`column ${name} not on ${table.name}`);
  return column.id;
}

function stubFor(reference: ReferenceRow, sourceColumnId: string): string {
  const stub = reference.columns?.find(
    (c) => c.sourceColumnId === sourceColumnId,
  );
  if (!stub) throw new Error(`no stub for ${sourceColumnId}`);
  return stub.id;
}

test.beforeAll(async () => {
  agent = new McpClient(await mintAccessToken(EDITOR_STORAGE_STATE));
  await agent.connect();

  const project = await agent.expectOk<{ id: string }>("create_project", {
    name: `Reference guards ${Date.now()}`,
  });
  S.project = project.id;
  const source = await agent.expectOk<{ id: string }>("create_whiteboard", {
    projectId: S.project,
    name: "Source",
  });
  const local = await agent.expectOk<{ id: string }>("create_whiteboard", {
    projectId: S.project,
    name: "Local",
  });
  S.source = source.id;
  S.local = local.id;

  await agent.expectOk("batch_schema_update", {
    whiteboardId: S.source,
    tables: [
      {
        name: "customers",
        columns: [{ name: "id", dataType: "uuid", isPrimaryKey: true }],
      },
      {
        name: "orders",
        columns: [
          { name: "id", dataType: "uuid", isPrimaryKey: true },
          { name: "customer_id", dataType: "uuid" },
          { name: "parent_id", dataType: "uuid" },
        ],
      },
    ],
  });
  const board = await agent.expectOk<{ tables: Array<TableRow> }>("get_board", {
    whiteboardId: S.source,
  });
  const customers = board.tables.find((t) => t.name === "customers")!;
  const orders = board.tables.find((t) => t.name === "orders")!;
  S.customersTable = customers.id;
  S.customersId = columnId(customers, "id");
  S.ordersTable = orders.id;
  S.ordersId = columnId(orders, "id");
  S.ordersCustomerId = columnId(orders, "customer_id");
  S.ordersParentId = columnId(orders, "parent_id");

  const ordersRef = await agent.expectOk<ReferenceRow>(
    "create_table_reference",
    {
      whiteboardId: S.local,
      sourceWhiteboardId: S.source,
      sourceTableId: S.ordersTable,
      sourceColumnIds: [S.ordersId, S.ordersCustomerId, S.ordersParentId],
      positionX: 100,
      positionY: 100,
    },
  );
  const customersRef = await agent.expectOk<ReferenceRow>(
    "create_table_reference",
    {
      whiteboardId: S.local,
      sourceWhiteboardId: S.source,
      sourceTableId: S.customersTable,
      sourceColumnIds: [S.customersId],
      positionX: 600,
      positionY: 100,
    },
  );
  S.ordersRef = ordersRef.table.id;
  S.ordersRefId = stubFor(ordersRef, S.ordersId);
  S.ordersRefCustomerId = stubFor(ordersRef, S.ordersCustomerId);
  S.ordersRefParentId = stubFor(ordersRef, S.ordersParentId);
  S.customersRef = customersRef.table.id;
  S.customersRefId = stubFor(customersRef, S.customersId);
});

test.afterAll(async () => {
  if (!S.project) return;
  const project = await agent.callTool("list_projects", {});
  const row = (project.data as Array<{ id: string; name: string }>).find(
    (p) => p.id === S.project,
  );
  if (row) {
    await agent.callTool("delete_project", {
      projectId: S.project,
      confirmName: row.name,
    });
  }
});

test("create_column on a reference node is refused with the reason", async () => {
  const result = await agent.callTool("create_column", {
    tableId: S.ordersRef,
    name: "is_review_required",
    dataType: "boolean",
  });
  expect(result.isError).toBe(true);
  expect(JSON.stringify(result.data)).toContain(REFUSAL);

  const refs = await agent.expectOk<{ references: Array<ReferenceRow> }>(
    "list_table_references",
    { whiteboardId: S.local },
  );
  const orders = refs.references.find((r) => r.table.id === S.ordersRef)!;
  expect(orders.columns?.map((c) => c.name)).not.toContain(
    "is_review_required",
  );
});

test("batch_schema_update addColumns on a reference node is refused with the reason", async () => {
  const result = await agent.callTool("batch_schema_update", {
    whiteboardId: S.local,
    addColumns: [
      { tableId: S.customersRef, name: "is_quantified", dataType: "boolean" },
    ],
  });
  expect(JSON.stringify(result.data)).toContain(REFUSAL);

  const refs = await agent.expectOk<{ references: Array<ReferenceRow> }>(
    "list_table_references",
    { whiteboardId: S.local },
  );
  const customers = refs.references.find((r) => r.table.id === S.customersRef)!;
  expect(customers.columns?.map((c) => c.name)).toEqual(["id"]);
});

test("a relationship between two reference nodes is accepted", async () => {
  const rel = await agent.expectOk<{ id: string }>("create_relationship", {
    whiteboardId: S.local,
    sourceTableId: S.ordersRef,
    sourceColumnId: S.ordersRefCustomerId,
    targetTableId: S.customersRef,
    targetColumnId: S.customersRefId,
    cardinality: "MANY_TO_ONE",
  });
  expect(rel.id).toBeTruthy();
});

test("a relationship from a reference node to itself is accepted", async () => {
  const rel = await agent.expectOk<{ id: string }>("create_relationship", {
    whiteboardId: S.local,
    sourceTableId: S.ordersRef,
    sourceColumnId: S.ordersRefParentId,
    targetTableId: S.ordersRef,
    targetColumnId: S.ordersRefId,
    cardinality: "MANY_TO_ONE",
  });
  expect(rel.id).toBeTruthy();
});

test("re-target counts a relationship between two dropped stubs once", async () => {
  // Keep only customer_id: the self relationship (parent_id -> id) loses both
  // ends, and the ref-to-ref relationship keeps its customer_id end.
  const result = await agent.expectOk<{ deletedRelationships?: number }>(
    "update_table_reference",
    { tableId: S.ordersRef, sourceColumnIds: [S.ordersCustomerId] },
  );
  expect(result.deletedRelationships).toBe(1);

  // get_board lists each relationship under its source table.
  const board = await agent.expectOk<{
    tables: Array<{
      outgoingRelationships?: Array<{ id: string; targetTableId: string }>;
    }>;
  }>("get_board", { whiteboardId: S.local });
  const relationships = board.tables.flatMap(
    (t) => t.outgoingRelationships ?? [],
  );
  expect(relationships).toHaveLength(1);
  expect(relationships[0].targetTableId).toBe(S.customersRef);
});
