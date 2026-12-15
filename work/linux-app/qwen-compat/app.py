"""Responses transport adapter for Qwen4's supported reasoning levels."""
from contextlib import asynccontextmanager
import json
import httpx
from fastapi import FastAPI, Request
from fastapi.responses import StreamingResponse, Response


def normalize(body):
    # Preserve all tools, inputs and generation settings other than the two
    # reasoning aliases that Qwen4 explicitly rejects.
    for reasoning in (body.get('reasoning'), body.get('chat_template_kwargs')):
        if isinstance(reasoning, dict):
            key = 'effort' if reasoning is body.get('reasoning') else 'reasoning_effort'
            if reasoning.get(key) == 'medium':
                reasoning[key] = 'high'
            elif reasoning.get(key) == 'none':
                reasoning[key] = 'off'
    if body.get('reasoning_effort') == 'medium':
        body['reasoning_effort'] = 'high'
    elif body.get('reasoning_effort') == 'none':
        body['reasoning_effort'] = 'off'
    return body


@asynccontextmanager
async def lifespan(app):
    async with httpx.AsyncClient(timeout=httpx.Timeout(600, connect=5), trust_env=False) as client:
        app.state.client = client
        yield

app = FastAPI(lifespan=lifespan)


@app.api_route('/v1/{path:path}', methods=['GET', 'POST'])
async def proxy(path: str, request: Request):
    payload = await request.body()
    if request.method == 'POST' and path in ('responses', 'chat/completions'):
        try:
            payload = json.dumps(normalize(json.loads(payload))).encode()
        except (ValueError, TypeError):
            return Response('Invalid JSON', status_code=400)
    headers = {k: v for k, v in request.headers.items()
               if k.lower() not in ('host', 'content-length', 'connection', 'transfer-encoding')}
    upstream = app.state.client.build_request(request.method, 'http://127.0.0.1:18080/v1/' + path,
        params=request.query_params, headers=headers, content=payload)
    try:
        response = await app.state.client.send(upstream, stream=True)
    except httpx.HTTPError:
        return Response('Model upstream unavailable', status_code=502)
    async def stream():
        try:
            async for chunk in response.aiter_raw():
                yield chunk
        finally:
            await response.aclose()
    return StreamingResponse(stream(), status_code=response.status_code,
        headers={k: v for k, v in response.headers.items()
                 if k.lower() not in ('content-length', 'transfer-encoding', 'connection', 'content-encoding')})
