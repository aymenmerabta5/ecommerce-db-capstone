// Shared event types. A change event is one row of sync.change_log plus the
// payload the trigger captured; seq is the replay watermark.

export type Entity = 'customer' | 'product' | 'category' | 'review' | 'order';
export type Op = 'I' | 'U' | 'D';

export interface OrderItem {
  product_id: number;
  qty: number;
  unit_price: number | string;
}

export interface ChangeEvent extends Record<string, unknown> {
  seq: number;
  entity: Entity;
  op: Op;
}

export interface ChangeRow {
  seq: number;
  entity: Entity;
  op: Op;
  entity_key: string;
  payload: Record<string, unknown>;
}
