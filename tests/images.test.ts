import fs from "node:fs";
import os from "node:os";
import path from "node:path";
import { afterEach, beforeEach, describe, expect, it, vi } from "vitest";
import {
  MAX_IMAGE_UPLOAD_BYTES,
  ImageUploadError,
  deleteStoredImage,
  detectImageFormat,
  fetchRelatedImage,
  resolveImagePath,
  saveUploadedImage,
} from "../src/lib/media/images";
import { POST as uploadImageRoute } from "../src/app/api/images/route";
import {
  DELETE as deleteImageRoute,
  GET as getImageRoute,
} from "../src/app/api/images/[filename]/route";

let destPath: string;
let originalGeminiKey: string | undefined;

beforeEach(() => {
  destPath = path.join(os.tmpdir(), `gerakkata-img-${Date.now()}-${Math.random()}.jpg`);
  originalGeminiKey = process.env.GEMINI_API_KEY;
  delete process.env.GEMINI_API_KEY;
});

afterEach(() => {
  vi.unstubAllGlobals();
  if (originalGeminiKey === undefined) delete process.env.GEMINI_API_KEY;
  else process.env.GEMINI_API_KEY = originalGeminiKey;
  fs.rmSync(destPath, { force: true });
});

const FAKE_JPEG = Buffer.concat([Buffer.from([0xff, 0xd8, 0xff, 0xe0]), Buffer.alloc(2048)]);

const OPENVERSE_OK = {
  results: [
    {
      title: "a cat sitting on a mat",
      url: "https://example.com/cat.jpg",
      width: 800,
      height: 600,
      mime_type: "image/jpeg",
    },
  ],
};

const WIKIMEDIA_OK = {
  query: {
    pages: {
      "1": {
        title: "File:Cat.jpg",
        imageinfo: [
          {
            url: "https://upload.wikimedia.org/wikipedia/commons/Cat.jpg",
            mime: "image/jpeg",
            width: 800,
            height: 600,
          },
        ],
      },
    },
  },
};

describe("fetchRelatedImage", () => {
  it("saves an image on Openverse success", async () => {
    const fetchMock = vi.fn(async (input: RequestInfo | URL) => {
      const url = String(input);
      if (url.includes("api.openverse.org")) {
        return new Response(JSON.stringify(OPENVERSE_OK), { status: 200 });
      }
      return new Response(FAKE_JPEG, { status: 200 });
    });
    vi.stubGlobal("fetch", fetchMock);

    const result = await fetchRelatedImage("cat", destPath);

    expect(result).toBe(true);
    expect(fs.existsSync(destPath)).toBe(true);
    expect(fs.statSync(destPath).size).toBeGreaterThanOrEqual(1024);
  });

  it("returns false when both sources have no results", async () => {
    const fetchMock = vi.fn(async (input: RequestInfo | URL) => {
      const url = String(input);
      if (url.includes("api.openverse.org")) {
        return new Response(JSON.stringify({ results: [] }), { status: 200 });
      }
      if (url.includes("commons.wikimedia.org")) {
        return new Response(JSON.stringify({ query: { pages: {} } }), { status: 200 });
      }
      return new Response(FAKE_JPEG, { status: 200 });
    });
    vi.stubGlobal("fetch", fetchMock);

    const result = await fetchRelatedImage("cat", destPath);

    expect(result).toBe(false);
    expect(fs.existsSync(destPath)).toBe(false);
  });

  it("falls back to Wikimedia when Openverse has no usable candidates", async () => {
    const fetchMock = vi.fn(async (input: RequestInfo | URL) => {
      const url = String(input);
      if (url.includes("api.openverse.org")) {
        return new Response(JSON.stringify({ results: [] }), { status: 200 });
      }
      if (url.includes("commons.wikimedia.org")) {
        return new Response(JSON.stringify(WIKIMEDIA_OK), { status: 200 });
      }
      return new Response(FAKE_JPEG, { status: 200 });
    });
    vi.stubGlobal("fetch", fetchMock);

    const result = await fetchRelatedImage("cat", destPath);

    expect(result).toBe(true);
    expect(fs.existsSync(destPath)).toBe(true);
  });
});


describe("scene image upload helpers", () => {
  let imageDir: string;
  let originalImageDir: string | undefined;

  beforeEach(() => {
    originalImageDir = process.env.GERAKKATA_IMAGE_DIR;
    imageDir = fs.mkdtempSync(path.join(os.tmpdir(), "gerakkata-images-"));
    process.env.GERAKKATA_IMAGE_DIR = imageDir;
  });

  afterEach(() => {
    if (originalImageDir === undefined) delete process.env.GERAKKATA_IMAGE_DIR;
    else process.env.GERAKKATA_IMAGE_DIR = originalImageDir;
    fs.rmSync(imageDir, { recursive: true, force: true });
  });

  const PNG_HEADER = Buffer.from([0x89, 0x50, 0x4e, 0x47, 0x0d, 0x0a, 0x1a, 0x0a, 0, 0, 0, 0]);
  const JPEG_HEADER = Buffer.from([0xff, 0xd8, 0xff, 0xe0, 0, 0, 0, 0]);
  const GIF_HEADER = Buffer.from("GIF89a0000", "ascii");
  const WEBP_HEADER = Buffer.concat([
    Buffer.from("RIFF", "ascii"),
    Buffer.from([0, 0, 0, 0]),
    Buffer.from("WEBP", "ascii"),
  ]);

  it("detects supported formats from magic bytes", () => {
    expect(detectImageFormat(PNG_HEADER)).toBe("png");
    expect(detectImageFormat(JPEG_HEADER)).toBe("jpg");
    expect(detectImageFormat(GIF_HEADER)).toBe("gif");
    expect(detectImageFormat(WEBP_HEADER)).toBe("webp");
    expect(detectImageFormat(Buffer.from("not an image"))).toBeNull();
  });

  it("saves an uploaded image using its detected extension", () => {
    const filename = saveUploadedImage(PNG_HEADER);
    expect(filename.endsWith(".png")).toBe(true);
    const saved = path.join(imageDir, filename);
    expect(fs.existsSync(saved)).toBe(true);
    expect(fs.readFileSync(saved)).toEqual(PNG_HEADER);
  });

  it("rejects empty, oversized, and non-image uploads", () => {
    expect(() => saveUploadedImage(Buffer.alloc(0))).toThrow(ImageUploadError);
    expect(() => saveUploadedImage(Buffer.alloc(MAX_IMAGE_UPLOAD_BYTES + 1))).toThrow(/5 MB/);
    expect(() => saveUploadedImage(Buffer.from("hello world"))).toThrow(/JPG, PNG, WebP, atau GIF/);
    expect(fs.readdirSync(imageDir)).toEqual([]);
  });

  it("deletes stored files and keeps traversal attempts inside the image dir", () => {
    const filename = saveUploadedImage(JPEG_HEADER);
    expect(deleteStoredImage(filename)).toBe(true);
    expect(fs.existsSync(path.join(imageDir, filename))).toBe(false);
    expect(deleteStoredImage(filename)).toBe(false);
    expect(deleteStoredImage("..")).toBe(false);
    expect(path.dirname(resolveImagePath(".."))).toBe(path.resolve(imageDir));
    expect(path.dirname(resolveImagePath("../outside.png"))).toBe(path.resolve(imageDir));
  });

  it("uploads, serves, and deletes a scene image through the API routes", async () => {
    const form = new FormData();
    form.append("file", new File([PNG_HEADER], "photo.png", { type: "image/png" }));
    const uploadResponse = await uploadImageRoute(
      new Request("http://localhost/api/images", { method: "POST", body: form }),
    );
    expect(uploadResponse.status).toBe(200);
    const uploaded = (await uploadResponse.json()) as { filename: string; url: string };
    expect(uploaded.filename.endsWith(".png")).toBe(true);
    expect(uploaded.url).toBe(`/api/images/${uploaded.filename}`);
    expect(fs.existsSync(path.join(imageDir, uploaded.filename))).toBe(true);

    const getResponse = await getImageRoute(
      new Request(`http://localhost${uploaded.url}`),
      { params: Promise.resolve({ filename: uploaded.filename }) },
    );
    expect(getResponse.status).toBe(200);
    expect(getResponse.headers.get("content-type")).toBe("image/png");
    expect(Buffer.from(await getResponse.arrayBuffer())).toEqual(PNG_HEADER);

    const deleteResponse = await deleteImageRoute(
      new Request(`http://localhost${uploaded.url}`, { method: "DELETE" }),
      { params: Promise.resolve({ filename: uploaded.filename }) },
    );
    expect(deleteResponse.status).toBe(200);
    expect(fs.existsSync(path.join(imageDir, uploaded.filename))).toBe(false);

    const missingResponse = await deleteImageRoute(
      new Request(`http://localhost${uploaded.url}`, { method: "DELETE" }),
      { params: Promise.resolve({ filename: uploaded.filename }) },
    );
    expect(missingResponse.status).toBe(404);
  });

  it("rejects invalid uploads through the API route", async () => {
    const fakeForm = new FormData();
    fakeForm.append("file", new File([Buffer.from("not really an image")], "fake.png", { type: "image/png" }));
    const fakeResponse = await uploadImageRoute(
      new Request("http://localhost/api/images", { method: "POST", body: fakeForm }),
    );
    expect(fakeResponse.status).toBe(400);

    const wrongTypeForm = new FormData();
    wrongTypeForm.append("file", new File([PNG_HEADER], "page.html", { type: "text/html" }));
    const wrongTypeResponse = await uploadImageRoute(
      new Request("http://localhost/api/images", { method: "POST", body: wrongTypeForm }),
    );
    expect(wrongTypeResponse.status).toBe(400);
    expect(fs.readdirSync(imageDir)).toEqual([]);
  });
});
