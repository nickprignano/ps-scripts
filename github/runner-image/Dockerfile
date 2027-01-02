# Research project, use at your own risk, no warranty.
# Generic public GitHub Actions self-hosted runner image for Azure Container Apps Jobs.
# Contains only open-source CLI tooling and PowerShell modules: zero secrets, IDs, or private data.

FROM ghcr.io/actions/actions-runner:latest

LABEL org.opencontainers.image.source="https://github.com/nickprignano/ps-scripts" \
      org.opencontainers.image.description="Generic self-hosted GitHub Actions runner image for Azure Container Apps Jobs" \
      org.opencontainers.image.licenses="CC0-1.0"

USER root
ENV DEBIAN_FRONTEND=noninteractive

# Base utilities, Python YAML support, and ShellCheck.
RUN apt-get update -qq \
    && apt-get install -y -qq --no-install-recommends \
      ca-certificates \
      gnupg \
      openssl \
      wget \
      tar \
      apt-transport-https \
      python3 \
      python3-pip \
      python3-venv \
      python3-yaml \
      shellcheck \
    && rm -rf /var/lib/apt/lists/*

# Microsoft apt repositories (PowerShell 7 and Azure CLI) on Ubuntu 24.04 (noble).
RUN mkdir -p -m 755 /etc/apt/keyrings \
    && curl -fsSL https://packages.microsoft.com/keys/microsoft.asc | gpg --dearmor -o /etc/apt/keyrings/microsoft.gpg \
    && chmod go+r /etc/apt/keyrings/microsoft.gpg \
    && curl -fsSL https://packages.microsoft.com/config/ubuntu/24.04/packages-microsoft-prod.deb -o /tmp/packages-microsoft-prod.deb \
    && dpkg -i /tmp/packages-microsoft-prod.deb \
    && rm -f /tmp/packages-microsoft-prod.deb \
    && echo "deb [arch=$(dpkg --print-architecture) signed-by=/etc/apt/keyrings/microsoft.gpg] https://packages.microsoft.com/repos/azure-cli/ noble main" > /etc/apt/sources.list.d/azure-cli.list \
    && apt-get update -qq \
    && apt-get install -y -qq --no-install-recommends powershell azure-cli \
    && rm -rf /var/lib/apt/lists/*

# GitHub CLI (gh).
RUN mkdir -p -m 755 /etc/apt/keyrings \
    && curl -fsSL https://cli.github.com/packages/githubcli-archive-keyring.gpg -o /etc/apt/keyrings/githubcli-archive-keyring.gpg \
    && chmod go+r /etc/apt/keyrings/githubcli-archive-keyring.gpg \
    && echo "deb [arch=$(dpkg --print-architecture) signed-by=/etc/apt/keyrings/githubcli-archive-keyring.gpg] https://cli.github.com/packages stable main" > /etc/apt/sources.list.d/github-cli.list \
    && apt-get update -qq \
    && apt-get install -y -qq --no-install-recommends gh \
    && rm -rf /var/lib/apt/lists/*

# HashiCorp Terraform.
RUN curl -fsSL https://apt.releases.hashicorp.com/gpg | gpg --dearmor -o /usr/share/keyrings/hashicorp-archive-keyring.gpg \
    && chmod go+r /usr/share/keyrings/hashicorp-archive-keyring.gpg \
    && echo "deb [arch=$(dpkg --print-architecture) signed-by=/usr/share/keyrings/hashicorp-archive-keyring.gpg] https://apt.releases.hashicorp.com noble main" > /etc/apt/sources.list.d/hashicorp.list \
    && apt-get update -qq \
    && apt-get install -y -qq --no-install-recommends terraform \
    && rm -rf /var/lib/apt/lists/*

# Google Cloud CLI (gcloud).
RUN curl -fsSL https://packages.cloud.google.com/apt/doc/apt-key.gpg | gpg --dearmor -o /usr/share/keyrings/cloud.google.gpg \
    && chmod go+r /usr/share/keyrings/cloud.google.gpg \
    && echo "deb [signed-by=/usr/share/keyrings/cloud.google.gpg] https://packages.cloud.google.com/apt cloud-sdk main" > /etc/apt/sources.list.d/google-cloud-sdk.list \
    && apt-get update -qq \
    && apt-get install -y -qq --no-install-recommends google-cloud-cli \
    && rm -rf /var/lib/apt/lists/*

# AWS CLI v2.
RUN curl -fsSL https://awscli.amazonaws.com/awscli-exe-linux-x86_64.zip -o /tmp/awscliv2.zip \
    && unzip -q /tmp/awscliv2.zip -d /tmp/awscli-install \
    && /tmp/awscli-install/aws/install --install-dir /usr/local/aws-cli --bin-dir /usr/local/bin --update \
    && rm -rf /tmp/awscliv2.zip /tmp/awscli-install

# Bicep CLI standalone binary.
RUN curl -fsSL https://github.com/Azure/bicep/releases/latest/download/bicep-linux-x64 -o /usr/local/bin/bicep \
    && chmod 0755 /usr/local/bin/bicep

# PowerShell modules installed system-wide so ephemeral runner jobs avoid runtime PSGallery pulls.
RUN pwsh -NoLogo -NoProfile -Command ' \
      $ErrorActionPreference = "Stop"; \
      Set-PSRepository -Name PSGallery -InstallationPolicy Trusted; \
      $modules = @( \
        "Az.Accounts", \
        "Az.Resources", \
        "Az.Storage", \
        "Az.Compute", \
        "Az.KeyVault", \
        "Az.Monitor", \
        "Az.OperationalInsights", \
        "Microsoft.Graph.Authentication" \
      ); \
      foreach ($m in $modules) { \
        Install-Module -Name $m -Scope AllUsers -Force -AllowClobber; \
      }; \
      Install-Module -Name Pester -MinimumVersion 5.5.0 -MaximumVersion 5.99.99 -Scope AllUsers -Force -AllowClobber \
    '

USER runner
WORKDIR /home/runner

# Point Azure CLI at the pre-installed Bicep binary so jobs do not download it at runtime.
RUN mkdir -p /home/runner/.azure/bin \
    && ln -sf /usr/local/bin/bicep /home/runner/.azure/bin/bicep \
    && az config set bicep.use_binary_from_path=if_found_in_ci
