import type { NextConfig } from "next";

const nextConfig: NextConfig = {
  // The container build (web/Dockerfile) sets NEXT_OUTPUT=standalone to get a
  // self-contained server bundle. Vercel builds leave it unset and keep the
  // platform's default output.
  output: process.env.NEXT_OUTPUT === "standalone" ? "standalone" : undefined,
};

export default nextConfig;
