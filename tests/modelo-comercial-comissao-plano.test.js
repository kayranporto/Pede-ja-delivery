"use strict";

const test = require("node:test");
const assert = require("node:assert/strict");
const fs = require("node:fs");
const path = require("node:path");

const root = path.resolve(__dirname, "..");
const read = (file) => fs.readFileSync(path.join(root, file), "utf8");
const migrationPath = "supabase/migrations/20261201010000_modelo_comercial_comissao_ou_plano.sql";

test("modelo Por comissão é o padrão gratuito e cobra 5%", () => {
  const sql = read(migrationPath);
  assert.match(sql, /'por-comissao'[\s\S]*?'Por comissão'/);
  assert.match(sql, /true,\s*true,\s*true,\s*0\.00,\s*'BRL'/);
  assert.match(sql, /"comissao_pedidos_percentual":5/);
  assert.match(sql, /set padrao_novos = true[\s\S]*?where slug = 'por-comissao'/);
  assert.match(sql, /set taxa_plataforma_percentual = case[\s\S]*?then 0[\s\S]*?else 5/);
});

test("somente plano mensal pago e ativo isenta a comissão", () => {
  const sql = read(migrationPath);
  assert.match(sql, /create or replace function private\.empresa_plano_pago_ativo/);
  assert.match(sql, /p\.interno = false/);
  assert.match(sql, /coalesce\(p\.preco_mensal, 0\) > 0/);
  assert.match(sql, /a\.status = 'ativa'/);
  assert.match(sql, /a\.periodo_fim is null or a\.periodo_fim >= now\(\)/);
  assert.match(sql, /now\(\) \+ interval '1 month'/);
  assert.match(sql, /a\.periodo_fim < now\(\) then 'expirada'/);
  assert.match(sql, /drop constraint if exists empresas_sem_comissao_check/);
});

test("restaurantes sem assinatura paga continuam operando com limites do plano por comissão", () => {
  const sql = read(migrationPath);
  assert.match(sql, /create or replace function private\.assinatura_empresa_valida/);
  assert.match(sql, /create or replace function private\.empresa_limite_valor/);
  assert.match(sql, /where p\.slug = 'por-comissao'/);
  assert.match(sql, /after insert or update of plano_id, status, periodo_inicio, periodo_fim/);
});

test("comissão é congelada por pedido entregue e cancelamento gera estorno", () => {
  const sql = read(migrationPath);
  assert.match(sql, /create table if not exists public\.comissoes_pedidos/);
  assert.match(sql, /pedido_id uuid not null unique/);
  assert.match(sql, /base_calculo numeric\(12,2\)/);
  assert.match(sql, /percentual numeric\(5,2\)/);
  assert.match(sql, /on conflict \(pedido_id\) do update/);
  assert.match(sql, /if new\.status = 'cancelado' then[\s\S]*?status = 'estornada'/);
  assert.match(sql, /after insert or update of status[\s\S]*?on public\.pedidos/);
  assert.match(sql, /v_codigo = 'FRETEGRATIS'[\s\S]*?v_desconto_produtos := 0/);
  assert.match(sql, /new\.subtotal, 0\) - v_desconto_produtos/);
  assert.match(sql, /from public, anon, authenticated/);
});

test("relatórios financeiro e administrativo usam o livro-razão, sem recalcular histórico pela taxa atual", () => {
  const sql = read(migrationPath);
  assert.match(sql, /create or replace function public\.empresa_relatorio_financeiro\(/);
  assert.match(sql, /create or replace function public\.empresa_relatorio_financeiro_acesso\(/);
  assert.match(sql, /sum\(c\.valor_comissao\) filter \(where c\.status <> 'estornada'\)/);
  assert.match(sql, /'comissao_pendente', v_pendente/);
  assert.match(sql, /create or replace function public\.admin_comissoes_resumo/);
});

test("painel do restaurante diferencia comissão de assinatura paga", () => {
  const source = read("js/modules/empresa-plano-4.3.js");
  assert.match(source, /plano\.cobranca/);
  assert.match(source, /cobranca\.modelo !== "assinatura"/);
  assert.match(source, /Comissão de 5%/);
  assert.match(source, /Plano pago ativo/);
});

test("painel administrativo explica a regra e mostra o modelo em vigor", () => {
  const source = read("js/modules/admin-planos-4.3.js");
  assert.match(source, /plano mensal pago e ativo = 0% de comissão/);
  assert.match(source, /item\.modelo_cobranca === "assinatura"/);
  assert.match(source, /Comissão • 5%/);
});
