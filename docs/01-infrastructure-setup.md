---
lab:
    title: 'Plan and prepare a GenAIOps solution'
    description: 'Deploy Microsoft Foundry resources and configure your development environment for building generative AI applications.'
    level: 200
    duration: 45 minutes
---

# Set up your Microsoft Foundry project

Allow approximately **45 minutes** for this exercise. Azure provisioning can take longer when the service is busy.

> **Note**: This lab assumes a pre-configured lab environment with Visual Studio Code, Azure CLI, and Python already installed.

## Lab framing (5–10 minutes)

**Scenario:** You are preparing the Trail Guide environment for a workshop. Setup must either produce verified resources or report a clear failure that your facilitator can investigate, rather than leaving you to retry indefinitely.

### Outcomes

By the end of the lab, you will:

1. Verify that the Foundry account, project, and configured model deployments were provisioned successfully.
1. Receive a response from your Trail Guide Agent.
1. Save a setup record with the result, number of deployment attempts, and an evidence-based next action.

### Post-workshop artifact and paths

Save the setup result and a short note recording the agent test result and your next action. Do not include credentials, access tokens, or the contents of your `.env` file. A failed setup record is useful troubleshooting evidence, but does not satisfy the first two outcomes.

The **Core Lab** is the required path: provision the environment, test the agent, and save your artifact. The optional starter-template comparison is a **Stretch Lab**. You can stop after Core and the close-out and still succeed.

## Introduction

In this exercise, you'll set up the foundational infrastructure needed for developing and deploying generative AI applications. You'll use the Azure Developer CLI (azd) to provision a Microsoft Foundry hub and project, along with supporting resources like Application Insights for monitoring.

You'll authenticate with Azure, provision all required cloud resources, and install the necessary Python dependencies. This will prepare your environment for building AI agents and applications in subsequent labs.

## Core Lab: Set up the environment (20–40 minutes)

All steps in this lab will be performed using Visual Studio Code and its integrated terminal.

### Create repository from template

To complete the tasks in this exercise, you'll create your own repository from the template to practice realistic workflows.

1. In a web browser, navigate to `https://github.com/MicrosoftLearning/mslearn-genaiops`.
1. Select **Use this template** > **Create a new repository**.
1. Enter a name for your repository (e.g., `mslearn-genaiops`).
1. Set the repository to **Public** or **Private** based on your preference.
1. Select **Create repository**.

### Clone the repository in Visual Studio Code

1. In Visual Studio Code, open the Command Palette by pressing **Ctrl+Shift+P**.
1. Type **Git: Clone** and select it.
1. Enter your repository URL: `https://github.com/[your-username]/mslearn-genaiops.git`
1. Select a location on your local machine to clone the repository.
1. When prompted, select **Open** to open the cloned repository in VS Code.

### Deploy Microsoft Foundry resources

You'll use the Azure Developer CLI to deploy all required Azure resources using the infrastructure files provided in this repository.

> **Note**: This repository includes pre-configured infrastructure files (`azure.yaml` and `infra/` folder) that define all the Azure resources needed for this lab.

1. In Visual Studio Code, open a new terminal by selecting **Terminal** > **New Terminal** from the menu.
1. Authenticate with Azure Developer CLI:

    ```powershell
    azd auth login
    ```

    This opens a browser window for Azure authentication. Sign in with your Azure credentials.

1. Authenticate with Azure CLI:

    ```powershell
    az login
    ```

    Sign in with your Azure credentials when prompted. This authentication is needed for the Python SDK and other Azure operations in subsequent labs.

    > ⚠️ **Important**
    > In some environments, the VS Code integrated terminal may crash or close during the interactive login flow.
    > If this happens, use device code authentication instead:
    > ```powershell
    > az login --use-device-code
    > ```

1. Provision resources with the [bounded setup wrapper](../scripts/setup-lab.ps1). In the repository root, replace `<subscription-id>` with the subscription ID provided for your lab:

    ```powershell
    .\scripts\setup-lab.ps1 `
      -EnvironmentName dev-trail-guide `
      -SubscriptionId "<subscription-id>" `
      -ResourceGroup rg-dev-trail-guide `
      -Location swedencentral `
      -InitializeEnvironment
    ```

    Use the environment name, resource group, and region assigned by your facilitator if they differ from the example. Keep these values unchanged on subsequent runs and omit `-InitializeEnvironment` once the environment exists. The wrapper rejects conflicting saved settings rather than silently changing them.

    The wrapper requires Windows PowerShell 5.1 or later on Windows. Authenticate both CLIs first, as shown above. It uses the signed-in user and template resource naming by default. If your lab blocks identity lookup or uses a service principal, ask the facilitator for the correct principal object ID and type; do not guess them.

    It runs `azd up` initially and retries only recognized transient **provisioning** failures with `azd provision`. It allows **three total provisioning attempts**, with increasing delays and jitter, within a default **1,800-second overall budget**. This budget is a stopping limit, not an expected setup duration. A facilitator can adjust it using `-TimeoutSeconds`.

    The terminal shows progress and the path of a local JSONL setup record in `logs\setup`. The wrapper verifies account, project, and model provisioning before reporting success. It does not test agent responses.

    > **Note**: If the default model deployment is unavailable in your region, ask the facilitator to select a compatible model in the `aiProjectDeploymentsJson` block in [infra/main.bicep](../infra/main.bicep). Pass its deployment name to the wrapper with `-RequiredModelDeployment "<deployment-name>"`. The wrapper does not switch models or regions automatically.

    **Direct alternative:** You can still run `azd up` without the wrapper and provide the environment name, subscription, and location when prompted. This uses the same Bicep ordering but does not include the wrapper's bounded recovery or setup record. Record your attempts manually if using this path.

    The command deploys the Bicep templates from the `infra/` folder. You'll see output like:

    ```
    (✓) Done: Resource group: rg-trail-gd-dev-trailguide-pr
    (✓) Done: Foundry: ai-account-pq7b5wqaoqljc
    (✓) Done: Log Analytics workspace: logs-pq7b5wqaoqljc
    (✓) Done: Foundry project: ai-account-pq7b5wqaoqljc/ai-project-dev-trail
    (✓) Done: Application Insights: appi-pq7b5wqaoqljc
    ```

    **Resources created:**
    - **Resource Group** - Container for all resources (e.g., `rg-trail-gd-dev-trailguide-pr`)
    - **Foundry (AI Services)** - The hub with access to Global Standard models like GPT-5.1 (the exact model can vary by region and availability)
    - **Foundry Project** - Your workspace for creating and managing agents
    - **Log Analytics Workspace** - Collects logs and telemetry data
    - **Application Insights** - Monitors agent performance and usage

    > **Note**: The core components you'll use are the Foundry hub and Project. The default template currently suggests GPT-5.1, but model availability varies by region and over time.

1. Create a `.env` file with the environment variables:

    ```powershell
    azd env get-values > .env
    ```
    
    > ⚠️ **Important – File Encoding**
    >
    > After generating the `.env` file, make sure it is saved using **UTF-8** encoding.
    >
    > In editors like **VS Code**, check the encoding indicator in the bottom-right corner.  
    > If it shows **UTF-16 LE** (or any encoding other than UTF-8), click it, choose **Save with Encoding**, and select **UTF-8**.
    >
    > Using the wrong encoding may cause environment variables to be read incorrectly


    This creates a `.env` file in your project root with all the provisioned resource information:
    - Resource names and IDs
    - Endpoints for AI Services and Project
    - Azure subscription and location details

    You can use these variables in your code and notebooks to connect to your Foundry resources.

### Install Python dependencies

Install the required Python packages to work with Microsoft Foundry in your applications.

1. In the VS Code terminal, create and activate a virtual environment:

    ```powershell
    python -m venv .venv
    .venv/Scripts/Activate.ps1
    ```

1. Install the required dependencies:

    ```powershell
    python -m pip install -r requirements.txt
    ```

    This installs all necessary dependencies including:
    - `azure-ai-projects` - SDK for working with Microsoft Foundry agents
    - `azure-identity` - Azure authentication
    - `python-dotenv` - Load environment variables
    - Other evaluation, testing, and development tools

### Configure agent settings

Add the required agent configuration to your environment variables.

1. In VS Code, open the `.env` file in the repository root.
1. Add the following lines at the end of the file:

    ```
    AGENT_NAME="trail-guide"
    MODEL_NAME="<model_name>"
    ```

    > **Note**: Set `MODEL_NAME` to the deployed chat model you want to use in your environment. For example, if you kept the template default and it is available in your region, you can use `gpt-5.1`.

1. Save the file.

### Create your first agent

Deploy the initial version of the Trail Guide Agent to Microsoft Foundry.

1. In the VS Code terminal, navigate to the agent directory:

    ```powershell
    cd src/agents/trail_guide_agent
    ```

1. Run the agent creation script:

    ```powershell
    python trail_guide_agent.py
    ```

    You should see output confirming the agent was created:

    ```
    Agent created (id: agent_xxx, name: trail-guide, version: 1)
    ```

### Test your agent

Interact with your deployed agent from the terminal to verify it's working correctly.

1. In the VS Code terminal, navigate back to the repository root:

    ```powershell
    cd ../../..
    ```

1. Run the interactive test script:

    ```powershell
    python src/tests/interact_with_agent.py
    ```

1. When prompted, ask the agent a question about hiking, for example:

    ```
    I want to go hiking this weekend near Seattle. Any suggestions?
    ```

1. The agent will respond with trail recommendations. Continue the conversation or type `exit` to quit.

    ```
    Agent: I'd recommend checking out Rattlesnake Ledge Trail...
    ```

    ```
    exit
    ```

## Verify your deployment

After deployment completes, verify that all resources are accessible and your agent is deployed.

1. In a web browser, open the [Microsoft Foundry portal](https://ai.azure.com) at `https://ai.azure.com` and sign in using your Azure credentials.
1. In the home page, select your newly created project from the list.
1. In the left navigation, select **Agents** to see your deployed Trail Guide Agent.
1. Verify you can see your agent (e.g., `trail-guide`) in the list.

### Save your setup artifact

Save the JSONL file whose path the wrapper printed (or a manually recorded result for direct `azd up`) and add a short note:

- Which account, project, and model deployment did you verify?
- Did the agent return a response?
- How many provisioning attempts were needed?
- What would you do next in your environment, based on this evidence?

Share only a sanitized copy with your facilitator. A successful infrastructure deployment does not, by itself, prove that authentication and model inference work; the agent interaction is the end-to-end checkpoint.

## Troubleshooting setup reliability

### Operation conflicts are not soft deletion

For an error such as:

```text
RequestConflict: Another operation is in progress on the resource
'.../Microsoft.CognitiveServices/accounts/...'. Please try again later.
```

Azure is reporting an overlapping operation, even if the summary suggests an existing or soft-deleted resource. A successful unchanged retry is consistent with transient contention; it does not identify which operation was responsible.

The Bicep template sequences model deployments, project creation, and the optional hosted-agent capability host before creating connections. Model deployments are also serialized within their loop. This reduces overlap within this deployment, but cannot prevent other deployments, lab automation, or Azure backend operations from touching the account. It does not reserve model capacity.

Do not delete or purge the account, change its name, or reset the lab as the first response. Keep the same environment and resource settings. If you use `azd up` directly, wait for the active operation to settle before retrying; do not start another command in a second terminal.

### What automatic recovery does and does not cover

The wrapper retries only recognized operation-in-progress conflicts, throttling (429), and temporary service-unavailable (503) errors. Nested permanent or unknown errors stop recovery. Quota/capacity allocation errors do not become retryable merely because the outer error says `ServiceUnavailable`. Read-only verification queries have their own three-try limit within the same overall budget; they do not trigger redeployment.

Recovery requires sufficient access to read the target deployment and account state. With template-generated account names, the wrapper must discover the account from the current deployment or successful azd outputs. If identity, scope, or error details cannot be established safely, it stops instead of guessing. Ask the facilitator to investigate the reported limitation.

After timeout or cancellation, the wrapper stops its own local child processes, **not** the Azure deployment. Azure operations may still be running. Do not immediately start another setup command; have the facilitator check the deployment first. The local environment lock prevents duplicate wrappers on the same machine, but cannot block direct `azd up` commands, another machine, or platform automation.

Setup records contain selected identifiers, states, attempt/error classifications, and available correlation IDs. Full CLI output and environment files are not written to them. The records are ignored by Git, but still contain resource identifiers: review them before sharing. A `verified` event records infrastructure success; a `failure` or `stopped` event is evidence for investigation, not a successful lab outcome.

| Failure | Appropriate next action |
| --- | --- |
| Recognized operation-in-progress conflict, throttling, or temporary service unavailability | Allow bounded recovery; stop and escalate if the recovery limit is reached. |
| Quota or model-capacity allocation failure | Ask the facilitator to verify subscription quota and approved model/region availability. Serialization cannot supply missing capacity. |
| Authorization or policy denial | Ask the facilitator to verify the lab identity, role assignments, and policies. Repeated deployment attempts do not repair permissions. |
| Confirmed soft-deleted account or genuine name collision | Ask the resource owner to investigate recovery or naming. Do not automatically purge a resource. |
| Unknown or mixed errors | Preserve sanitized error details and escalate instead of assuming the failure is transient. |

### Facilitator: Request Skillable investigation

Use a private support ticket rather than posting subscription details or diagnostic files publicly:

> **Subject: Intermittent Azure Foundry provisioning conflicts in student lab setup**
>
> Students intermittently receive `RequestConflict` ("Another operation is in progress") on a `Microsoft.CognitiveServices` account during provisioning. Retrying the same environment has succeeded in observed cases, but disrupts the lab. Please correlate the failed and successful deployment operations with Azure Activity Logs and lab lifecycle automation to identify the overlapping operation and caller. Check whether startup, cleanup, subscription reuse, or policy remediation touches the account while students deploy.
>
> Please assess per-student resource isolation, readiness checks before students begin, staggered cohort provisioning, and whether per-student resources can be provisioned and verified before lab access. If no competing operation is visible, please escalate to Azure support with the deployment, request, and correlation IDs for resource-provider investigation.

Include:

- Lab profile/version and instance ID, repository commit, and azd, Azure CLI, and Bicep versions.
- Target subscription, resource group, account, region, model/SKU, and hosted-agent setting.
- UTC timestamps for the failure and retry, deployment names, leaf operation errors, and available request/correlation IDs.
- Frequency across fresh/reused lab instances, concurrent student launches, attempt counts, and observed setup duration.
- Sanitized diagnostic output only. Never attach credentials, tokens, full environment files, or unreviewed debug logs.

Ask support to check cohort-wide model quotas separately from the operation conflict. More lab-VM CPU/RAM or model quota is not an established remedy for this particular error. Pre-provisioning also requires a clear resource owner: this template still manages the account when an account name is supplied, rather than treating it as read-only.

Before rolling out reliability changes to a class, pilot at least five fresh lab instances and a same-environment redeployment. Compare first-attempt success, automatic recovery, manual interventions, and observed duration. Verify agent responses as well as resource provisioning. Local script and Bicep tests cannot establish Skillable or Azure availability.

## (OPTIONAL) Explore the Microsoft Foundry starter template

If you have extra time and want to explore alternative project structures, you can experiment with the official Microsoft Foundry starter template.

This is a stretch exercise designed to help you understand different approaches to structuring AI projects.

1. In a **new directory** (outside of this lab), initialize a new project from the starter template:

    ```powershell
    mkdir ai-foundry-exploration
    cd ai-foundry-exploration
    azd init --template Azure-Samples/ai-foundry-starter-basic
    ```

1. Review the generated files and compare them to the structure used in this lab:
    - `azure.yaml` - Project configuration
    - `infra/` - Infrastructure as Code (Bicep) files
    - Additional sample code and configurations

1. *Optionally*, you can deploy this template to a separate Azure environment to see how it compares:

    ```powershell
    azd up
    ```

    > **Important**: This will create additional Azure resources and may incur costs. Be sure to clean up resources when done by running `azd down`.

**Observe → Compare → Decide:** Compare the setup evidence and required resources with your Core Lab. Which template would you choose for your environment, and why? Add a comparison and recommendation to your artifact; deployment of the alternative is not required.

## Close-out (5 minutes)

- Which outcomes did we achieve?
- What artifact did you produce?
- What would you do next in your environment?

Share artifacts rather than only reporting that commands completed.

## Where to find other labs

You can explore additional labs and exercises in the [Microsoft Foundry Learning Portal](https://ai.azure.com) or refer to the course's **lab section** for other available activities.
