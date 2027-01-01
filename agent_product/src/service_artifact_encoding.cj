package agent_product

import agent_host_runtime
import agent_host_runtime.*

import agent_domain.*
import oros.json.*
import json_support.*

func serviceArtifactAppendText(args: AgentValue): String { agent_host_runtime.hostServiceArtifactAppendText(args) }

func serviceArtifactBase64(value: String): String { agent_host_runtime.hostServiceArtifactBase64(value) }

