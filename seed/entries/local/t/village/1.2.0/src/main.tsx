import { StrictMode } from "react";
import { createRoot } from "react-dom/client";
import Village from "./Village";
import "./index.css";

createRoot(document.getElementById("root")!).render(
  <StrictMode>
    <Village />
  </StrictMode>
);
