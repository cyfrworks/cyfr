import { StrictMode } from "react";
import { createRoot } from "react-dom/client";
import Kanban from "./Kanban";
import "./index.css";

createRoot(document.getElementById("root")!).render(
  <StrictMode>
    <Kanban />
  </StrictMode>
);
