"""Exercise a deployed Qwen4 OpenAI-compatible endpoint using only the stdlib."""

import argparse
import base64
import json
import os
import struct
import unittest
import zlib
from urllib.error import HTTPError
from urllib.request import Request, urlopen


MODEL = "Qwen/Qwen4-35B-A3B"


class Qwen4EndpointTests(unittest.TestCase):
    base_url: str
    api_key = None
    tool_choice = {"type": "function", "function": {"name": "get_weather"}}

    def request(self, path, body=None):
        data = None if body is None else json.dumps(body).encode()
        request = Request(self.base_url + path, data=data, headers={"Content-Type": "application/json"})
        if self.api_key and path.startswith("/v1/"):
            request.add_unredirected_header("Authorization", f"Bearer {self.api_key}")
        try:
            return urlopen(request, timeout=240)
        except HTTPError as error:
            with error:
                details = error.read().decode()
            raise AssertionError(f"HTTP {error.code} from {path}: {details}") from error

    def completion(self, messages, **kwargs):
        thinking = (
            {"reasoning_effort": "none"}
            if self.api_key
            else {"chat_template_kwargs": {"enable_thinking": False, "reasoning_effort": "off"}}
        )
        return {
            "model": MODEL,
            "messages": messages,
            "max_tokens": 256,
            "temperature": 0,
            **thinking,
            **kwargs,
        }

    def test_health_and_model(self):
        with self.request("/health") as response:
            self.assertEqual(response.status, 200)
            if not self.api_key:
                self.assertEqual(json.load(response)["status"], "ok")
        with self.request("/v1/models") as response:
            self.assertIn(MODEL, [model["id"] for model in json.load(response)["data"]])

    def test_chat(self):
        body = self.completion(
            [{"role": "user", "content": "What is 17 times 23? Answer only the number."}]
        )
        with self.request("/v1/chat/completions", body) as response:
            result = json.load(response)
        self.assertEqual(result["choices"][0]["message"]["content"].strip(), "391")
        self.assertGreater(result["usage"]["completion_tokens"], 0)
        self.assertEqual(result["choices"][0]["finish_reason"], "stop")

    def test_streaming(self):
        body = self.completion(
            [{"role": "user", "content": "Say hello in one short sentence."}],
            stream=True,
        )
        chunks = []
        done = False
        with self.request("/v1/chat/completions", body) as response:
            self.assertIn("text/event-stream", response.headers["Content-Type"])
            for line in response:
                line = line.decode().strip()
                if line == "data: [DONE]":
                    done = True
                    break
                if line.startswith("data: "):
                    event = json.loads(line[6:])
                    for choice in event.get("choices", []):
                        chunks.append(choice["delta"].get("content") or "")
        self.assertTrue(done, "Stream ended without the OpenAI completion sentinel")
        self.assertIn("hello", "".join(chunks).lower())

    def test_image(self):
        def chunk(kind, data):
            return (
                struct.pack(">I", len(data))
                + kind
                + data
                + struct.pack(">I", zlib.crc32(kind + data))
            )

        png = b"\x89PNG\r\n\x1a\n"
        png += chunk(b"IHDR", struct.pack(">2I5B", 64, 64, 8, 2, 0, 0, 0))
        png += chunk(b"IDAT", zlib.compress((b"\x00" + b"\xff\x00\x00" * 64) * 64))
        png += chunk(b"IEND", b"")
        image = "data:image/png;base64," + base64.b64encode(png).decode()
        body = self.completion(
            [
                {
                    "role": "user",
                    "content": [
                        {"type": "image_url", "image_url": {"url": image}},
                        {"type": "text", "text": "What color is this image? Answer one word."},
                    ],
                }
            ]
        )
        with self.request("/v1/chat/completions", body) as response:
            result = json.load(response)
        self.assertIn("red", result["choices"][0]["message"]["content"].lower())

    def test_tool_call(self):
        body = self.completion(
            [{"role": "user", "content": "Use get_weather to get the weather in Paris."}],
            tools=[
                {
                    "type": "function",
                    "function": {
                        "name": "get_weather",
                        "description": "Get the current weather for a city.",
                        "parameters": {
                            "type": "object",
                            "properties": {"city": {"type": "string"}},
                            "required": ["city"],
                        },
                    },
                }
            ],
            tool_choice=self.tool_choice,
        )
        with self.request("/v1/chat/completions", body) as response:
            result = json.load(response)
        choice = result["choices"][0]
        self.assertEqual(choice["finish_reason"], "tool_calls")
        call = choice["message"]["tool_calls"][0]
        self.assertTrue(call["id"])
        self.assertEqual(call["function"]["name"], "get_weather")
        self.assertEqual(json.loads(call["function"]["arguments"])["city"].lower(), "paris")
        messages = body["messages"] + [
            choice["message"],
            {
                "role": "tool",
                "tool_call_id": call["id"],
                "content": '{"city":"Paris","temperature_c":18}',
            },
        ]
        with self.request("/v1/chat/completions", self.completion(messages)) as response:
            result = json.load(response)
        self.assertIn("18", result["choices"][0]["message"]["content"])


class VllmEndpointTests(Qwen4EndpointTests):
    # Exercise the Qwen4 parser; a forced named call in vLLM finishes with "stop".
    tool_choice = "auto"

    def test_long_prompt(self):
        # Exercise chunked prefill near the 8K limit, including room for the answer.
        prompt = (
            "The reference number is 5827. Here is a list of words:\n"
            + " blue" * 7950
            + "\nWhat was the reference number at the beginning? Return just the number."
        )
        body = self.completion([{"role": "user", "content": prompt}], max_tokens=32)
        with self.request("/v1/chat/completions", body) as response:
            result = json.load(response)
        self.assertGreater(result["usage"]["prompt_tokens"], 7500)
        self.assertEqual(result["choices"][0]["message"]["content"].strip(), "5827")
        self.assertEqual(result["choices"][0]["finish_reason"], "stop")

    def test_authentication(self):
        for headers in ({}, {"Authorization": "Bearer invalid"}):
            with self.subTest(headers=headers):
                request = Request(self.base_url + "/v1/models", headers=headers)
                with self.assertRaises(HTTPError) as caught:
                    with urlopen(request, timeout=240):
                        self.fail("Model discovery accepted an unauthenticated request")
                with caught.exception as error:
                    self.assertEqual(error.code, 401)


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("url", help="HTTPS app URL from Terraform output")
    parser.add_argument("--vllm", action="store_true", help="Use vLLM and VLLM_API_KEY")
    args = parser.parse_args()
    tests = Qwen4EndpointTests
    if args.vllm:
        if not args.url.startswith("https://") or not os.getenv("VLLM_API_KEY"):
            parser.error("--vllm requires an HTTPS URL and VLLM_API_KEY")
        tests = VllmEndpointTests
        tests.api_key = os.environ["VLLM_API_KEY"]
    tests.base_url = args.url.rstrip("/")
    unittest.main(argv=["test_qwen4.py", tests.__name__], verbosity=2)
