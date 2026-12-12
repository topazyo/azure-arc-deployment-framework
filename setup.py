from setuptools import setup, find_packages

with open("README.md", "r", encoding="utf-8") as fh:
    long_description = fh.read()

setup(
    name="azure-arc-framework",
    version="1.0.0",
    author="Project Contributor",
    author_email="contributor@example.com",
    description="A comprehensive framework for Azure Arc deployment and management",
    long_description=long_description,
    long_description_content_type="text/markdown",
    url="https://github.com/project-owner/azure-arc-framework",
    packages=find_packages(where="src"),
    package_dir={"": "src"},
    classifiers=[
        "Development Status :: 4 - Beta",
        "Intended Audience :: System Administrators",
        "Programming Language :: Python :: 3",
        "Programming Language :: Python :: 3.11",
        "Programming Language :: Python :: 3.12",
        "Programming Language :: Python :: 3.13",
        "Programming Language :: PowerShell",
        "License :: OSI Approved :: MIT License",
        "Operating System :: Microsoft :: Windows",
        "Topic :: System :: Systems Administration",
    ],
    python_requires=">=3.11",
    install_requires=[
        # Ranges here; the exact pins are in requirements.txt (AR-66).
        "numpy>=1.19.0",
        "pandas>=2.0",
        "scikit-learn>=0.24.0",
        "scipy>=1.17",
        "joblib>=1.6",
        "jsonschema>=4.23",
    ],
    extras_require={
        'dev': [
            'pytest>=6.0.0',
            'pytest-cov>=2.12.0',
            'black>=21.5b2',
            'flake8>=3.9.0',
            'mypy>=0.910',
        ],
        'optional': [],
    },
)