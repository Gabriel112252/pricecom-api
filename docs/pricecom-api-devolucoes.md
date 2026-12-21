# Pricecom → Sistema de devoluções: API de devoluções do TikTok Shop

Este documento explica como o sistema de devoluções (FastAPI) lê as devoluções e os
cancelamentos do TikTok Shop pelo Pricecom e como recebe os avisos de mudança de status.
Shopee, Mercado Livre e Shein não passam por aqui.

## Regras que não mudam

- O TikTok só conversa com o Pricecom. O app autorizado na loja é o **Pricecom**
  (Partner Center, ID 7660775666855266069). O sistema de devoluções nunca chama a API do
  TikTok direto, nunca pede token, nunca renova token e nunca usa app próprio no TikTok.
- A API é **só leitura**. Aprovar, recusar ou reembolsar uma devolução continua sendo feito
  no Seller Center.
- Se o Pricecom responder `503` com `tiktok_sem_autorizacao`, o token do TikTok no Pricecom
  venceu ou foi revogado. O sistema de devoluções só avisa a equipe. Quem resolve é o dono do
  Pricecom: ele reconecta o TikTok Shop no Pricecom Hub.
- Os avisos (webhooks) podem atrasar ou se perder. Use a listagem como fonte de verdade.
  Rode uma releitura periódica, por exemplo a cada 30 minutos, com `updated_from` = última
  leitura menos 1 hora.

## Variáveis do `.env`

| Variável | O que é |
|---|---|
| `PRICECOM_API_URL` | URL base da API: `https://pricecom-pricecom-api.dzxtro.easypanel.host/api/devolucoes/v1` |
| `PRICECOM_API_KEY` | Chave de API do Pricecom, com escopo `devolucoes:read`. Começa com `pcd_`. É entregue à parte e nunca vai para o código nem para o git. |
| `PRICECOM_WEBHOOK_SECRET` | Segredo que o Pricecom usa para assinar os avisos repassados. É entregue à parte. É o mesmo valor configurado no Pricecom como `DEVOLUCOES_WEBHOOK_SECRET`. |

```env
PRICECOM_API_URL=https://pricecom-pricecom-api.dzxtro.easypanel.host/api/devolucoes/v1
PRICECOM_API_KEY=
PRICECOM_WEBHOOK_SECRET=
```

## Autenticação

Toda chamada leva o cabeçalho:

```
X-Api-Key: <valor de PRICECOM_API_KEY>
```

A chave só abre as rotas abaixo. Ela não dá acesso a nenhuma outra parte do Pricecom.
A chave pode ser revogada a qualquer momento. Quando isso acontece, as chamadas passam a
responder `401`, e é preciso pedir uma chave nova ao dono do Pricecom.

```python
import os, httpx

PRICECOM = httpx.Client(
    base_url=os.environ["PRICECOM_API_URL"],
    headers={"X-Api-Key": os.environ["PRICECOM_API_KEY"]},
    timeout=30,
)
```

## Erros

Todos os erros têm o mesmo formato:

```json
{ "error": { "code": "parametro_invalido", "message": "page_size deve estar entre 10 e 50" } }
```

| HTTP | `code` | Significado e o que fazer |
|---|---|---|
| 401 | `chave_invalida` | A chave está ausente, errada ou revogada. Não tente de novo; avise a equipe. |
| 403 | `sem_escopo` | A chave não tem o escopo `devolucoes:read`. |
| 404 | `nao_encontrada` | O TikTok não conhece essa devolução. |
| 422 | `parametro_invalido` | Algum parâmetro está errado. A mensagem diz qual. |
| 429 | `tiktok_limite` | O TikTok limitou as chamadas. Espere (respeite `Retry-After` quando vier) e tente de novo. |
| 502 | `tiktok_erro` | O TikTok respondeu com erro. Tente de novo mais tarde, com espera crescente. |
| 503 | `tiktok_sem_autorizacao` | O token do Pricecom no TikTok venceu ou foi revogado. Avise a equipe e pare de tentar até alguém reconectar. |

## Datas nos filtros

Os filtros `created_from`, `created_to`, `updated_from` e `updated_to` aceitam três formatos:

- `YYYY-MM-DD`: o dia inteiro no horário de Brasília. No `_to`, o dia informado entra na busca:
  `created_to=2026-12-20` busca até 20/12 às 23:59:59.
- Data e hora ISO 8601, por exemplo `2026-12-20T15:00:00-03:00`.
- Unix em segundos, por exemplo `1766246400`.

`_from` é inclusivo e `_to` é exclusivo (no formato `YYYY-MM-DD`, o `_to` já aponta para o
início do dia seguinte).

Nas respostas, todas as datas do TikTok (`create_time`, `update_time` etc.) vêm em Unix em
segundos (UTC). Os valores em dinheiro vêm como texto (`"157.19"`), em BRL.

## Paginação

As listagens devolvem `next_page_token`. Para ler a próxima página, repita a mesma chamada
com os mesmos filtros e `page_token=<next_page_token>`. Quando `next_page_token` vier `null`,
acabou. `total_count` é o total que o TikTok informa para os filtros usados.

```python
def todas_as_devolucoes(**filtros):
    token = None
    while True:
        params = {**filtros, "page_size": 50}
        if token:
            params["page_token"] = token
        r = PRICECOM.get("/tiktok/returns", params=params)
        r.raise_for_status()
        body = r.json()
        yield from body["returns"]
        token = body["next_page_token"]
        if not token:
            break
```

## Rotas

### 1. Listar devoluções

`GET /tiktok/returns`

| Parâmetro | Tipo | Descrição |
|---|---|---|
| `created_from`, `created_to` | data | Filtra pela data em que a devolução foi aberta. |
| `updated_from`, `updated_to` | data | Filtra pela última mudança da devolução. Use estes para a releitura periódica. |
| `status` | lista separada por vírgula | Um ou mais `return_status` (ver tabela de status). |
| `type` | lista | `REFUND`, `RETURN_AND_REFUND`, `REPLACEMENT`. |
| `order_id` | lista | IDs de pedido do TikTok (só dígitos), até 50. |
| `return_id` | lista | IDs de devolução (só dígitos), até 50. |
| `page_size` | número | De 10 a 50. O padrão é 50. |
| `page_token` | texto | Vem de `next_page_token`. |
| `sort_by` | texto | `create_time` (padrão) ou `update_time`. |
| `sort_order` | texto | `DESC` (padrão, as mais recentes primeiro) ou `ASC`. |

Exemplo:

```
GET /tiktok/returns?updated_from=2026-12-20&status=RETURN_OR_REFUND_REQUEST_PENDING,BUYER_SHIPPED_ITEM&page_size=50
```

Resposta `200`. Cada item de `returns` é o objeto do TikTok sem alteração
(Search Returns 202309):

```json
{
  "returns": [
    {
      "return_id": "4041743519508366900",
      "order_id": "585048935026951732",
      "return_status": "RETURN_OR_REFUND_REQUEST_PENDING",
      "return_type": "REFUND",
      "return_reason": "ecom_order_delivered_refund_and_return_reason_damaged",
      "return_reason_text": "Package arrived damaged. Example: spilled liquid, damaged box.",
      "create_time": 1785166760,
      "update_time": 1785166760,
      "role": "BUYER",
      "refund_amount": {
        "currency": "BRL",
        "refund_total": "157.19",
        "refund_subtotal": "157.19",
        "refund_shipping_fee": "0",
        "refund_tax": "0"
      },
      "discount_amount": [
        {
          "currency": "BRL",
          "product_seller_discount": "365.25",
          "product_platform_discount": "17.46",
          "shipping_fee_seller_discount": "0",
          "shipping_fee_platform_discount": "0"
        }
      ],
      "return_line_items": [
        {
          "return_line_item_id": "3541743519508366900",
          "order_line_item_id": "2541743519508366900",
          "product_name": "Produto Exemplo Hidrabene",
          "seller_sku": "SKU-EXEMPLO-01",
          "sku_id": "1741743519508366900",
          "sku_name": "Padrão",
          "refund_amount": { "currency": "BRL", "refund_total": "157.19", "refund_subtotal": "157.19", "refund_shipping_fee": "0", "refund_tax": "0" },
          "product_image": { "url": "https://p16-oec-va.ibyteimg.com/example.jpeg", "width": 200, "height": 200 }
        }
      ]
    }
  ],
  "next_page_token": "eyJvZmZzZXQiOjEwfQ==",
  "total_count": 1866
}
```

Os campos mais úteis:

- `order_id` é o número do pedido TikTok. É ele que liga a devolução à NF no Datalake.
- `return_line_items[].seller_sku` é o SKU devolvido.
- `refund_amount.refund_total` é o valor do reembolso.

O TikTok pode mandar campos a mais, como `arbitration_status`, `return_tracking_number`,
`return_provider_name`, `seller_next_action_response` e `return_warehouse_address`, dependendo
do tipo e da fase da devolução. Trate todo campo como opcional.

### 2. Detalhe de uma devolução

`GET /tiktok/returns/{return_id}`

`return_id` deve ter só dígitos. A resposta traz a devolução, no mesmo formato de um item da
listagem, e o histórico dela (Get Return Records 202309):

```json
{
  "return": { "return_id": "4041743519508366900", "order_id": "585048935026951732", "return_status": "BUYER_SHIPPED_ITEM", "...": "..." },
  "records": [
    {
      "event": "ORDER_RETURN",
      "role": "BUYER",
      "description": "Customer submitted a return request",
      "reason_text": "Wrong product was sent",
      "note": "Reach an agreement with the buyer",
      "images": [ { "url": "https://...", "width": 200, "height": 200 } ],
      "videos": [ { "url": "https://...", "cover": "https://...", "width": 200, "height": 200 } ],
      "create_time": 1690451136
    }
  ],
  "records_error": null
}
```

Se só o histórico falhar, a devolução vem do mesmo jeito, com `records: null` e o motivo em
`records_error`. Se o TikTok não conhecer o `return_id`, a resposta é `404`.

Para achar as devoluções de um pedido, use a listagem com `order_id=<id>`.

### 3. Listar cancelamentos

`GET /tiktok/cancellations`

| Parâmetro | Tipo | Descrição |
|---|---|---|
| `created_from`, `created_to`, `updated_from`, `updated_to` | data | Iguais aos da listagem de devoluções. |
| `status` | lista | Um ou mais `cancel_status` (ver tabela). |
| `type` | lista | `CANCEL` (cancelado pelo vendedor ou pelo sistema) ou `BUYER_CANCEL` (pedido pelo comprador). |
| `order_id` | lista | IDs de pedido, até 50. |
| `cancel_id` | lista | IDs de cancelamento, até 50. |
| `page_size` | número | De 1 a 50. O padrão é 50. |
| `page_token`, `sort_by`, `sort_order` | | Iguais aos da listagem de devoluções. |

Resposta `200`, com cada item no formato do TikTok (Search Cancellations 202309):

```json
{
  "cancellations": [
    {
      "cancel_id": "4035318504086604100",
      "order_id": "577087614418520388",
      "cancel_type": "BUYER_CANCEL",
      "cancel_status": "CANCELLATION_REQUEST_COMPLETE",
      "role": "BUYER",
      "cancel_reason": "ecom_order_to_ship_canceled_reason_created_by_mistakes",
      "cancel_reason_text": "Order created by mistake",
      "create_time": 1690451136,
      "update_time": 1690451136,
      "seller_next_action_response": [ { "action": "SELLER_RESPOND_CANCEL", "deadline": 1690554680 } ],
      "refund_amount": { "currency": "BRL", "refund_total": "89.90", "...": "..." }
    }
  ],
  "next_page_token": null,
  "total_count": 1
}
```

## Status

### Devolução (`return_status`)

| Status | Significado |
|---|---|
| `RETURN_OR_REFUND_REQUEST_PENDING` | O comprador abriu o pedido de devolução ou reembolso, que aguarda análise do vendedor. |
| `AWAITING_BUYER_RESPONSE` | O vendedor ofereceu outra solução (por exemplo, reembolso parcial) e espera a resposta do comprador. |
| `REFUND_OR_RETURN_REQUEST_REJECT` | O vendedor recusou o pedido. |
| `AWAITING_BUYER_SHIP` | A devolução foi aprovada e espera o comprador postar o produto. Se ele não postar no prazo, o pedido fecha sozinho. |
| `BUYER_SHIPPED_ITEM` | O comprador postou o produto de volta. |
| `REJECT_RECEIVE_PACKAGE` | O vendedor inspecionou o produto devolvido e recusou. |
| `RETURN_OR_REFUND_REQUEST_SUCCESS` | O pedido foi aceito e o comprador vai ser reembolsado. |
| `RETURN_OR_REFUND_REQUEST_COMPLETE` | O reembolso foi feito. Status final. |
| `RETURN_OR_REFUND_REQUEST_CANCEL` | O comprador ou o sistema fechou o pedido. Status final. |
| `REPLACEMENT_REQUEST_PENDING` | O comprador pediu a troca por um item igual. |
| `REPLACEMENT_REQUEST_REJECT` | O vendedor recusou a troca. |
| `REPLACEMENT_REQUEST_REFUND_SUCCESS` | O vendedor reembolsou em vez de trocar. |
| `REPLACEMENT_REQUEST_CANCEL` | O comprador cancelou a troca. |
| `REPLACEMENT_REQUEST_COMPLETE` | O vendedor aprovou a troca. |

O TikTok pode criar status novos. Guarde qualquer valor que chegar sem quebrar o sistema.
A documentação do aviso de webhook também cita esse status escrito como
`RETURN_OR_REFUND__REQUEST_CANCELLED`, com dois sublinhados. Se ele chegar, trate como
`RETURN_OR_REFUND_REQUEST_CANCEL`.

### Cancelamento (`cancel_status`)

| Status | Significado |
|---|---|
| `CANCELLATION_REQUEST_PENDING` | O cancelamento foi pedido e aguarda resposta. |
| `CANCELLATION_REQUEST_SUCCESS` | O vendedor ou o sistema aceitou o cancelamento. |
| `CANCELLATION_REQUEST_CANCEL` | O comprador ou o sistema desistiu do cancelamento. A documentação do aviso de webhook escreve `CANCELLATION_REQUEST_CANCELLED`; trate os dois como iguais. |
| `CANCELLATION_REQUEST_COMPLETE` | O pedido foi cancelado e o comprador foi reembolsado. Status final. |

## Avisos repassados (webhooks)

Quando o TikTok avisa o Pricecom, o Pricecom repassa o aviso para:

```
POST https://38-17-89-22.sslip.io/devolucoes/webhooks/tiktok
```

São repassados quatro tipos de aviso:

| `event` | `tiktok_type` | Quando chega |
|---|---|---|
| `return_status_change` | 12 | O status de uma devolução mudou. |
| `cancellation_status_change` | 11 | O status de um cancelamento mudou. |
| `seller_deauthorization` | 6 | A loja desautorizou o app Pricecom. A API vai passar a responder `503`. |
| `upcoming_authorization_expiration` | 7 | A autorização da loja vai vencer. Esse aviso chega 30 dias antes e depois todo dia. |

### Cabeçalhos

| Cabeçalho | Valor |
|---|---|
| `Content-Type` | `application/json` |
| `X-Pricecom-Event` | O mesmo valor de `event` no corpo. |
| `X-Pricecom-Delivery` | ID do aviso no Pricecom. Ele se repete quando o Pricecom tenta entregar de novo. |
| `X-Pricecom-Timestamp` | Unix em segundos do momento do envio. |
| `X-Pricecom-Signature` | `sha256=` seguido do HMAC-SHA256 em hexadecimal minúsculo de `"<X-Pricecom-Timestamp>.<corpo cru>"`, com a chave `PRICECOM_WEBHOOK_SECRET`. |

### Corpo

```json
{
  "source": "pricecom",
  "provider": "tiktok",
  "event": "return_status_change",
  "tiktok_type": 12,
  "tts_notification_id": "7327112393057371910",
  "shop_id": "7494049642642441621",
  "timestamp": 1644412885,
  "data": {
    "order_id": "576486316948490001",
    "return_role": "BUYER",
    "return_type": "REFUND",
    "return_status": "RETURN_OR_REFUND_REQUEST_PENDING",
    "return_id": "576486316948490001",
    "create_time": 1627587600,
    "update_time": 1644412885
  },
  "pricecom_event_id": 1234,
  "received_at": "2026-12-21T10:00:00-03:00"
}
```

`data` é exatamente o que o TikTok mandou:

- **Devolução (12):** `order_id`, `return_id`, `return_role` (`BUYER`, `SELLER` ou `SYSTEM`),
  `return_type`, `return_status`, `create_time` e `update_time`.
- **Cancelamento (11):** `order_id`, `cancel_id`, `cancellations_role`, `cancel_status` e
  `create_time`.
- **Desautorização (6):** `message` (texto). **Expiração (7):** os campos que o TikTok mandar;
  trate todos como opcionais.

O aviso só diz que algo mudou. Para ter a devolução completa, com itens, valores e motivo,
chame `GET /tiktok/returns/{return_id}` (ou a listagem com `order_id`) depois de receber o
aviso.

### Como responder

- Valide a assinatura **antes** de ler o JSON, usando o corpo cru exatamente como chegou.
- Recuse avisos com `X-Pricecom-Timestamp` a mais de 5 minutos do relógio local.
  Responda `401` se a assinatura ou o horário não baterem.
- Responda `2xx` rápido, em menos de 10 segundos, e faça o trabalho pesado depois.
  Se a resposta não for `2xx`, o Pricecom tenta de novo, com espera crescente, por algumas
  horas.
- O mesmo aviso pode chegar mais de uma vez. Use `tts_notification_id` para descartar os
  repetidos.

```python
import hashlib, hmac, os, time
from fastapi import FastAPI, Header, HTTPException, Request

app = FastAPI()
SECRET = os.environ["PRICECOM_WEBHOOK_SECRET"].encode()

@app.post("/devolucoes/webhooks/tiktok")
async def aviso_tiktok(
    request: Request,
    x_pricecom_timestamp: str = Header(...),
    x_pricecom_signature: str = Header(...),
):
    raw = await request.body()  # corpo cru, antes de qualquer parse
    try:
        ts = int(x_pricecom_timestamp)
    except ValueError:
        raise HTTPException(401, "timestamp inválido")
    if abs(time.time() - ts) > 300:
        raise HTTPException(401, "aviso fora da janela de 5 minutos")

    esperado = "sha256=" + hmac.new(
        SECRET, x_pricecom_timestamp.encode() + b"." + raw, hashlib.sha256
    ).hexdigest()
    if not hmac.compare_digest(esperado, x_pricecom_signature):
        raise HTTPException(401, "assinatura inválida")

    aviso = await request.json()
    # 1. descartar se aviso["tts_notification_id"] já foi processado
    # 2. enfileirar: buscar GET /tiktok/returns/{return_id} e atualizar a devolução
    return {"ok": True}
```

Para testar a validação sem o Pricecom, gere um aviso assinado localmente:

```python
import hashlib, hmac, json, time, httpx, os
corpo = json.dumps({"event": "return_status_change", "tiktok_type": 12,
                    "tts_notification_id": "teste-1", "data": {"return_id": "1"}}).encode()
ts = str(int(time.time()))
assinatura = "sha256=" + hmac.new(os.environ["PRICECOM_WEBHOOK_SECRET"].encode(),
                                  ts.encode() + b"." + corpo, hashlib.sha256).hexdigest()
httpx.post("http://localhost:8000/devolucoes/webhooks/tiktok", content=corpo,
           headers={"Content-Type": "application/json", "X-Pricecom-Timestamp": ts,
                    "X-Pricecom-Signature": assinatura, "X-Pricecom-Event": "return_status_change"})
```

## Fluxo recomendado

1. **Carga inicial:** leia `GET /tiktok/returns?created_from=<data inicial>&sort_order=ASC`
   paginando até o fim, e faça o mesmo em `GET /tiktok/cancellations`.
2. **Avisos:** a cada `return_status_change`, busque o detalhe da devolução. A cada
   `cancellation_status_change`, leia `GET /tiktok/cancellations?order_id=<order_id>`.
3. **Releitura:** a cada 30 minutos, leia com `updated_from` = última releitura menos 1 hora.
   Isso recupera os avisos que se perderam.
4. **Ligação com a NF:** use `order_id` para achar a NF no Datalake.
5. **Desautorização ou expiração:** ao receber `seller_deauthorization` ou
   `upcoming_authorization_expiration`, avise a equipe. Não tente reconectar nada.
